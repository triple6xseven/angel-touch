import SwiftUI
import EditingCore

extension QuickTool {
    var title: String {
        switch self {
        case .trimDuration: return "Trim / Duration"
        case .split: return "Split"
        case .duplicate: return "Duplicate"
        case .smartCrop: return "Smart crop"
        case .framing: return "Framing"
        case .colorGrade: return "Color grade"
        case .photoStudio: return "Photo studio"
        case .audioMix: return "Audio mix"
        case .beats: return "Cut to beats"
        case .highlights: return "Highlights"
        case .gameEvents: return "Game events"
        case .privacyMask: return "Privacy mask"
        case .subjectCutout: return "Subject cutout"
        case .videoEffects: return "Video effects"
        }
    }

    var symbol: String {
        switch self {
        case .trimDuration: return "timer"
        case .split: return "scissors"
        case .duplicate: return "plus.square.on.square"
        case .smartCrop: return "crop"
        case .framing: return "rectangle.split.1x2"
        case .colorGrade: return "circle.lefthalf.filled"
        case .photoStudio: return "camera.filters"
        case .audioMix: return "slider.horizontal.3"
        case .beats: return "metronome"
        case .highlights: return "sparkle.magnifyingglass"
        case .gameEvents: return "text.viewfinder"
        case .privacyMask: return "eye.slash"
        case .subjectCutout: return "person.crop.rectangle.badge.plus"
        case .videoEffects: return "sparkles"
        }
    }
}

/// A compact, persistent row alongside the timeline. Native menus are only
/// for configuring the row; pinned actions are usable directly.
struct QuickPocketView<ImportControl: View>: View {
    @Environment(\.editorPalette) private var palette
    @Binding var stored: String
    let available: Set<QuickTool>
    let isPhoto: Bool
    let awaitingSeek: Bool
    let invoke: (QuickTool) -> Void
    let allTools: () -> Void
    @ViewBuilder let importControl: () -> ImportControl
    @State private var reordering = false
    private var pocket: QuickPocket { QuickPocket(stored: stored == "__default__" ? nil : stored) }
    var body: some View {
        Group {
            if reordering {
                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        Text("Drag favorites").font(.caption.weight(.semibold))
                        Spacer(minLength: 0)
                        reorderButton
                    }
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 4)], spacing: 4) {
                            ForEach(pocket.tools, id: \.self) { item in
                                reorderTile(item)
                            }
                        }
                    }.frame(maxHeight: 140).scrollIndicators(.visible)
                }
            } else {
                GeometryReader { area in
                    HStack(spacing: 3) {
                        importControl()
                        directRail.layoutPriority(1)
                        if area.size.width >= 460 {
                            reorderButton
                            configure
                            catalog
                        } else {
                            compactManagement
                        }
                    }
                }.frame(height: 50)
            }
        }
        .padding(3).modifier(EditorGlass(radius: 11))
#if DEBUG
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("--angel-pocket-reorder-demo") { reordering = true }
        }
#endif
    }

    private var reorderButton: some View {
        Button {
            reordering.toggle()
        } label: {
            Image(systemName: reordering ? "checkmark.circle.fill" : "arrow.left.arrow.right")
                .font(.subheadline.weight(.semibold))
                .frame(width: 44, height: 44)
                .foregroundStyle(palette.mint)
        }.buttonStyle(.plain)
            .accessibilityLabel(reordering ? "Finish reordering favorites" : "Reorder favorites")
            .accessibilityIdentifier("workspace.quick.reorder")
            .disabled(pocket.tools.count < 2 && !reordering)
    }

    private var visibleTools: [QuickTool] { pocket.tools.filter { available.contains($0) } }

    private func displayName(_ item: QuickTool) -> String {
        item == .trimDuration ? (isPhoto ? "Duration" : "Trim") : item.title
    }

    private var directRail: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(visibleTools, id: \.self) { item in
                    Button { invoke(item) } label: { toolTile(item, editing: false) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("workspace.quick." + item.rawValue)
                        .disabled(item == .split && awaitingSeek)
                }
                if visibleTools.isEmpty {
                    Text("Pin tools here").font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                }
            }.fixedSize(horizontal: true, vertical: false)
        }.scrollIndicators(.visible)
    }

    private func toolTile(_ item: QuickTool, editing: Bool) -> some View {
        VStack(spacing: 2) {
            Image(systemName: editing ? "line.3.horizontal" : item.symbol)
                .font(.system(size: 16, weight: .semibold))
            Text(LocalizedStringKey(displayName(item)))
                .font(.caption2.weight(.medium)).lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }.frame(minWidth: 56, minHeight: 44)
            .foregroundStyle(available.contains(item) ? palette.mint : Color.secondary)
            .padding(.horizontal, 4)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
    }

    private func reorderTile(_ item: QuickTool) -> some View {
        toolTile(item, editing: true)
            .draggable(item.rawValue)
            .dropDestination(for: String.self) { values, _ in
                guard reordering, values.count == 1, let raw = values.first,
                      let source = QuickTool(rawValue: raw), source != item else { return false }
                var next = pocket
                next.move(source, to: item)
                guard next != pocket else { return false }
                stored = next.stored
                return true
            }
            .accessibilityLabel(LocalizedStringKey(item.title))
            .accessibilityHint("Drag to another favorite to reorder")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: move(item, by: 1)
                case .decrement: move(item, by: -1)
                @unknown default: break
                }
            }
    }

    private var compactManagement: some View {
        Menu {
            Button("Reorder favorites", systemImage: "arrow.left.arrow.right") { reordering = true }
                .disabled(pocket.tools.count < 2)
            Button("All tools", systemImage: "slider.horizontal.3", action: allTools)
            Section("Pin or unpin") {
                ForEach(QuickTool.allCases, id: \.self) { item in
                    Button {
                        var next = pocket; next.toggle(item); stored = next.stored
                    } label: {
                        Label(LocalizedStringKey(item.title), systemImage: pocket.tools.contains(item) ? "checkmark" : item.symbol)
                    }.disabled(!pocket.tools.contains(item) && pocket.tools.count >= QuickPocket.capacity)
                }
            }
            Button("Restore defaults", systemImage: "arrow.counterclockwise") { stored = "__default__" }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title2)
                .foregroundStyle(palette.mint)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Quick pocket options")
            .accessibilityIdentifier("workspace.quick.options")
    }

    private var configure: some View {
        Menu {
            Section("Pin or unpin") {
                ForEach(QuickTool.allCases, id: \.self) { item in
                    Button {
                        var next = pocket; next.toggle(item); stored = next.stored
                    } label: {
                        Label(LocalizedStringKey(item.title), systemImage: pocket.tools.contains(item) ? "checkmark" : item.symbol)
                    }.disabled(!pocket.tools.contains(item) && pocket.tools.count >= QuickPocket.capacity)
                }
            }
            Button("Restore defaults", systemImage: "arrow.counterclockwise") { stored = "__default__" }
        } label: {
            Image(systemName: "star.circle").font(.title2).frame(width: 44, height: 44)
                .foregroundStyle(palette.mint)
        }.buttonStyle(.plain).accessibilityLabel("Customize quick pocket")
         .accessibilityIdentifier("workspace.quick.customize")
    }

    private var catalog: some View {
        Button(action: allTools) {
            Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 44, height: 44)
                .foregroundStyle(palette.mint)
        }.buttonStyle(.plain).accessibilityLabel("All tools")
    }

    private func move(_ tool: QuickTool, by offset: Int) {
        var next = pocket; next.move(tool, by: offset); stored = next.stored
    }
}

/// Bounded, native SwiftUI controls; no navigation stack or full-screen sheet.
struct InlinePhotoDuration: View {
    @Environment(\.editorPalette) private var palette
    let clip: Clip
    let cancel: () -> Void
    let apply: (Int64) -> Void
    @State private var seconds: Double
    init(clip: Clip, cancel: @escaping () -> Void, apply: @escaping (Int64) -> Void) {
        self.clip = clip; self.cancel = cancel; self.apply = apply
        _seconds = State(initialValue: min(60, max(0.25, Double(clip.sourceDurationTicks) / Double(Project.timescale))))
    }
    private var ticks: Int64 { Int64((seconds * Double(Project.timescale)).rounded()) }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Duration").font(.caption.weight(.semibold))
                Spacer(minLength: 2)
                Text(String(format: "%.2f s", seconds)).font(.caption.monospacedDigit())
                Menu {
                    ForEach([1, 3, 5, 10, 30], id: \.self) { value in
                        Button("\(value)s") { seconds = Double(value) }
                    }
                } label: {
                    Image(systemName: "timer").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Duration presets")
                Button(action: cancel) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Cancel photo duration")
            }
            HStack(spacing: 6) {
                Slider(value: $seconds, in: 0.25...60, step: 0.25)
                    .accessibilityLabel("Photo duration").tint(palette.mint)
                    .frame(minHeight: 44)
                Button("Apply") { apply(ticks) }.font(.caption.weight(.bold))
                    .frame(minWidth: 56, minHeight: 44).buttonStyle(.plain)
                    .foregroundStyle(palette.ground)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 8))
                    .opacity(ticks == clip.sourceDurationTicks ? 0.45 : 1)
                    .disabled(ticks == clip.sourceDurationTicks)
            }
        }.padding(5).modifier(EditorGlass(radius: 11))
            .accessibilityIdentifier("workspace.inlineDuration")
    }
}

struct InlineVolume: View {
    @Environment(\.editorPalette) private var palette
    let clip: Clip
    let cancel: () -> Void
    let apply: (Int) -> Void
    let advanced: () -> Void
    @State private var gain: Double
    init(clip: Clip, cancel: @escaping () -> Void, apply: @escaping (Int) -> Void, advanced: @escaping () -> Void) {
        self.clip = clip; self.cancel = cancel; self.apply = apply; self.advanced = advanced
        _gain = State(initialValue: Double(clip.audioEnvelope?.gainPercent ?? 100))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("Volume").font(.caption.weight(.semibold))
                Spacer(minLength: 2)
                Text("\(Int(gain))%").font(.caption.monospacedDigit())
                Menu {
                    Button("Mute", systemImage: "speaker.slash") { gain = 0 }
                    Button("Restore 100%", systemImage: "speaker.wave.3") { gain = 100 }
                    Button("Advanced audio mix", systemImage: "slider.horizontal.3", action: advanced)
                } label: {
                    Image(systemName: "speaker.wave.2").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Volume presets and advanced mix")
                Button(action: cancel) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Cancel volume adjustment")
            }
            HStack(spacing: 6) {
                Slider(value: $gain, in: 0...100, step: 1)
                    .tint(palette.mint).accessibilityLabel("Clip volume")
                    .frame(minHeight: 44)
                Button("Apply") { apply(Int(gain)) }.font(.caption.weight(.bold))
                    .frame(minWidth: 56, minHeight: 44).buttonStyle(.plain)
                    .foregroundStyle(palette.ground)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 8))
                    .opacity(Int(gain) == (clip.audioEnvelope?.gainPercent ?? 100) ? 0.45 : 1)
                    .disabled(Int(gain) == (clip.audioEnvelope?.gainPercent ?? 100))
            }
        }.padding(5).modifier(EditorGlass(radius: 11))
            .accessibilityIdentifier("workspace.inlineVolume")
    }
}
