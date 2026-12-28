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
        case .beats: return "Find beats"
        case .highlights: return "Highlights"
        case .gameEvents: return "Game events"
        case .privacyMask: return "Privacy mask"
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
        case .videoEffects: return "sparkles"
        }
    }
}

/// A compact, persistent row alongside the timeline. Native menus are only
/// for configuring the row; pinned actions are usable directly.
struct QuickPocketView: View {
    @Environment(\.editorPalette) private var palette
    @Binding var stored: String
    let available: Set<QuickTool>
    let isPhoto: Bool
    let awaitingSeek: Bool
    let invoke: (QuickTool) -> Void
    let allTools: () -> Void
    private var pocket: QuickPocket { QuickPocket(stored: stored == "__default__" ? nil : stored) }
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                directRail
                configure
                catalog
            }.frame(minWidth: 270)
            HStack(spacing: 4) {
                compactMenu
                Spacer(minLength: 0)
                configure
                catalog
            }
        }
        .padding(3).modifier(EditorGlass(radius: 11))
    }

    private var visibleTools: [QuickTool] { pocket.tools.filter { available.contains($0) } }

    private func displayName(_ item: QuickTool) -> String {
        item == .trimDuration ? (isPhoto ? "Duration" : "Trim") : item.title
    }

    private var directRail: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(visibleTools, id: \.self) { item in
                    Button { invoke(item) } label: {
                        VStack(spacing: 2) {
                            Image(systemName: item.symbol).font(.system(size: 16, weight: .semibold))
                            Text(LocalizedStringKey(displayName(item)))
                                .font(.caption2.weight(.medium)).lineLimit(1)
                        }.frame(minWidth: 56, minHeight: 44)
                            .foregroundStyle(palette.mint)
                            .padding(.horizontal, 4)
                            .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
                    }.buttonStyle(.plain)
                     .accessibilityIdentifier("workspace.quick." + item.rawValue)
                     .disabled(item == .split && awaitingSeek)
                }
                if visibleTools.isEmpty {
                    Text("Pin tools here").font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                }
            }
        }.scrollIndicators(.hidden)
    }

    private var compactMenu: some View {
        Menu {
            ForEach(visibleTools, id: \.self) { item in
                Button { invoke(item) } label: {
                    Label(LocalizedStringKey(displayName(item)), systemImage: item.symbol)
                }.disabled(item == .split && awaitingSeek)
            }
            if visibleTools.isEmpty { Text("Use the star to pin tools") }
        } label: {
            Label("Pocket", systemImage: "star")
                .font(.caption.weight(.semibold))
                .frame(minHeight: 44).padding(.horizontal, 7)
                .foregroundStyle(palette.mint)
        }.buttonStyle(.plain).accessibilityLabel("Quick pocket")
         .accessibilityIdentifier("workspace.quick.compact")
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
            Section("Reorder favorites") {
                ForEach(pocket.tools, id: \.self) { item in
                    Menu(item.title) {
                        Button("Move left", systemImage: "arrow.left") { move(item, by: -1) }
                            .disabled(pocket.tools.first == item)
                        Button("Move right", systemImage: "arrow.right") { move(item, by: 1) }
                            .disabled(pocket.tools.last == item)
                    }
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
