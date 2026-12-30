import SwiftUI
import EditingCore

/// Read-only rhythm markers and explicit navigation/edit actions. The project
/// controller owns source validation and all timeline mutation.
struct BeatCutTarget: Identifiable {
    let clip: Clip
    let name: String
    var id: UUID { clip.id }
}

struct BeatGuidePanel: View {
    @Environment(\.editorPalette) private var palette
    let guide: BeatGuide
    let observationCount: Int
    let sourceName: String
    let selected: Clip?
    let pictureTargets: [BeatCutTarget]
    let splitAtMarker: (Int64, Clip, BeatGuide) -> Void
    @State private var targetID: UUID?
    @State private var chosenMarker: Int64?
    let waitingForSeek: Bool
    let canNavigate: Bool
    let canEdit: Bool
    let canClear: Bool
    let previous: () -> Void
    let next: () -> Void
    let split: () -> Void
    let clear: () -> Void

    private var tempo: String {
        guard let bpm = guide.estimatedBPM, bpm.isFinite, bpm > 0 else {
            return "Tempo uncertain"
        }
        return "≈ " + bpm.formatted(.number.precision(.fractionLength(0...1))) + " BPM"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("Beat guide", systemImage: "metronome")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.mint)
                Spacer(minLength: 4)
                Button("Clear", action: clear).font(.caption.weight(.medium))
                    .frame(minHeight: 44)
                    .accessibilityLabel("Clear beat guide")
                    .disabled(!canClear)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(guide.timelineTicks.count) markers").font(.caption.monospacedDigit().weight(.semibold))
                    .accessibilityHint("Estimated from \(observationCount) measured audio windows")
                Spacer(minLength: 4)
                Text(tempo).font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(tempo + ", estimated tempo")
            }
            HStack(spacing: 5) {
                Text("Source · Lane \(guide.sourceClip.track)")
                    .font(.caption2.weight(.medium))
                Text(sourceName).font(.caption2).lineLimit(1)
            }.foregroundStyle(.secondary)
            rhythmStrip
            cutWorkshop
            DisclosureGroup("Playhead tools") {
                HStack(spacing: 8) {
                    guideButton("Previous", icon: "backward.end", action: previous)
                    guideButton("Next", icon: "forward.end", action: next)
                }.disabled(waitingForSeek || !canNavigate)
                Button(action: split) {
                    Label("Split near playhead", systemImage: "scissors")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.disabled(selected == nil || waitingForSeek || !canEdit)
                Text("Uses an observed beat within 200 ms of the playhead.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

        }.padding(11).background(palette.ground, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.hairline) }
    }

    private var target: BeatCutTarget? {
        pictureTargets.first(where: { $0.id == targetID }) ??
        pictureTargets.first(where: { $0.id == selected?.id }) ?? pictureTargets.first
    }
    private func time(_ ticks: Int64) -> String {
        String(format: "%.3f s", Double(ticks) / Double(Project.timescale))
    }
    @ViewBuilder private var cutWorkshop: some View {
        if let target {
            let markers = guide.markers(inside: target.clip)
            if let first = markers.first {
                let current = chosenMarker.flatMap { markers.contains($0) ? $0 : nil } ?? first
                let index = markers.firstIndex(of: current) ?? markers.startIndex
                Text("2 · Choose a picture to cut").font(.caption.weight(.semibold))
                Menu {
                    ForEach(pictureTargets) { item in
                        Button {
                            targetID = item.id; chosenMarker = nil
                        } label: { Label(item.name, systemImage: item.id == target.id ? "checkmark" : "film") }
                    }
                } label: {
                    HStack { Text(target.name).lineLimit(1); Spacer(); Image(systemName: "chevron.up.chevron.down") }
                        .frame(minHeight: 44).padding(.horizontal, 8)
                        .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
                }
                Text("3 · Choose an observed beat").font(.caption.weight(.semibold))
                HStack {
                    Button { chosenMarker = markers[index-1] } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }.disabled(index == markers.startIndex).accessibilityLabel("Earlier cut marker")
                    Spacer()
                    VStack {
                        Text(time(current)).monospacedDigit().font(.headline)
                        Text("\(index-markers.startIndex+1) / \(markers.count)").font(.caption2.monospacedDigit())
                    }
                    Spacer()
                    Button { chosenMarker = markers[index+1] } label: {
                        Image(systemName: "chevron.right").frame(width: 44, height: 44)
                    }.disabled(index+1 == markers.endIndex).accessibilityLabel("Later cut marker")
                }
                Button {
                    splitAtMarker(current,target.clip,guide)
                } label: {
                    Label("Cut picture on this beat",systemImage:"scissors")
                        .font(.subheadline.weight(.semibold)).frame(maxWidth:.infinity,minHeight:44)
                }.buttonStyle(.borderedProminent).tint(palette.mint)
                    .foregroundStyle(.black).disabled(!canEdit || !guide.permitsCut(at: current, inside: target.clip))
                if !guide.permitsCut(at: current, inside: target.clip) {
                    Text("This beat does not align with the clip’s speed grid. Choose another marker.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Text(LocalizedStringKey(target.id == guide.sourceClip.id
                     ? "This also splits the analyzed source, so its guide will need a new scan."
                     : "Only this picture is split. Music and other clips stay unchanged. Undo is available."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } else {
            Text("No picture overlaps these beats. Add or move a picture clip over the music, then reopen this guide.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// One path, at most 320 coalesced columns; marks are actual project
    /// timestamps across the guide's source clip only, not a fake waveform
    /// or moving playhead. No marker interpolation is performed.
    private var rhythmStrip: some View {
        Canvas { context, size in
            guard size.width.isFinite, size.width >= 1, size.height > 4 else { return }
            let columns = max(1, Int(min(320, size.width.rounded(.down))))
            var marked = Array(repeating: false, count: columns)
            for tick in guide.timelineTicks {
                guard let fraction = guide.fraction(of: tick) else { continue }
                let column = min(columns - 1, Int(fraction * Double(columns)))
                marked[column] = true
            }
            var bars = Path()
            for column in marked.indices where marked[column] {
                let x = (CGFloat(column) + 0.5) * size.width / CGFloat(columns)
                bars.move(to: CGPoint(x: x, y: 3))
                bars.addLine(to: CGPoint(x: x, y: size.height - 3))
            }
            context.stroke(bars, with: .color(palette.mint), lineWidth: 1)
        }.frame(height: 17)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 4))
            .allowsHitTesting(false)
            .accessibilityLabel("Read-only rhythm strip for the source clip")
            .accessibilityValue("\(guide.timelineTicks.count) measured markers")
    }

    private func guideButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain)
        .accessibilityHint("Pause and move to the \(title.lowercased()) beat marker")
    }
}

/// Reuses one review panel from the compact timeline rail and the Audio shelf.
/// A completed scan never inserts a new layout row; opening the guide is an
/// explicit action. Closing or clearing the popover keeps the workspace fixed.
struct BeatGuideAccess<LabelContent:View,PanelContent:View>:View {
    @ViewBuilder let label:()->LabelContent
    @ViewBuilder let panel:()->PanelContent
    @State private var presented=false

    var body:some View {
        Button { presented=true } label: { label() }
            .buttonStyle(.plain)
            .popover(isPresented:$presented) {
                VStack(spacing: 4) {
                    ScrollView { panel().padding(8) }.frame(maxHeight: 340)
                    Divider()
                    Button("Close"){presented=false}
                        .frame(maxWidth:.infinity,minHeight:44)
                }.frame(width:300)
                    .presentationCompactAdaptation(.popover)
                    .accessibilityIdentifier("beat.guide.panel")
            }
    }
}
