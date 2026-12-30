import SwiftUI
import EditingCore

/// Read-only rhythm markers and explicit navigation/edit actions. The project
/// controller owns source validation and all timeline mutation.
struct BeatGuidePanel: View {
    @Environment(\.editorPalette) private var palette
    let guide: BeatGuide
    let observationCount: Int
    let sourceName: String
    let selected: Clip?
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
            HStack(spacing: 8) {
                guideButton("Previous", icon: "backward.end", action: previous)
                guideButton("Next", icon: "forward.end", action: next)
            }.disabled(waitingForSeek || !canNavigate)
            Button(action: split) {
                Label("Split on beat", systemImage: "scissors")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).tint(palette.mint)
                .foregroundStyle(.black)
                .disabled(selected == nil || waitingForSeek || !canEdit)
                .accessibilityHint("Split the selected clip only at a marker within 200 milliseconds.")
            if waitingForSeek {
                Label("Seeking to timeline position…", systemImage: "clock")
                    .font(.caption).foregroundStyle(.secondary)
            } else if selected?.id == guide.sourceClip.id {
                Text("Select a different clip to cut against this guide without splitting its source. Split on beat uses markers within 200 ms.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let selected {
                Text("Cut target · Lane \(selected.track). The source stays separate. Split on beat requires a marker within 200 ms.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(11).background(palette.ground, in: RoundedRectangle(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.hairline) }
    }

    /// One path, at most 320 coalesced columns; marks are actual project
    /// timestamps across the guide's source clip only, not a fake waveform
    /// or moving playhead. No marker interpolation is performed.
    private var rhythmStrip: some View {
        Canvas { context, size in
            let start = guide.sourceClip.timelineStartTicks
            let duration = guide.sourceClip.sourceDurationTicks
            let (end, overflow) = start.addingReportingOverflow(duration)
            guard start >= 0, duration > 0, !overflow,
                  size.width.isFinite, size.width >= 1, size.height > 4 else { return }
            let columns = max(1, Int(min(320, size.width.rounded(.down))))
            var marked = Array(repeating: false, count: columns)
            for tick in guide.timelineTicks where tick >= start && tick < end {
                let fraction = Double(tick - start) / Double(duration)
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
    let hasGuide:Bool
    let canScan:Bool
    let scan:()->Void
    @ViewBuilder let label:()->LabelContent
    @ViewBuilder let panel:()->PanelContent
    @State private var presented=false

    var body:some View {
        Button {
            if hasGuide {presented=true}
            else if canScan {scan()}
        } label: {label()}
            .buttonStyle(.plain)
            .disabled(!hasGuide && !canScan)
            .popover(isPresented:$presented) {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        panel()
                        Button("Find beats for selected clip",systemImage:"waveform.path") {
                            presented=false;scan()
                        }.frame(minHeight:44)
                            .disabled(!canScan)
                        Button("Close"){presented=false}
                            .frame(maxWidth:.infinity,minHeight:44)
                    }.padding(8)
                }.frame(width:280).frame(maxHeight:320)
                    .presentationCompactAdaptation(.popover)
                    .accessibilityIdentifier("beat.guide.panel")
            }
            .onChange(of:hasGuide) {_,available in if !available {presented=false}}
    }
}
