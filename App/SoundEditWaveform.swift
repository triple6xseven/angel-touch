// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

func soundEditText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "SoundEdit", comment: "")
}

func soundEditFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: soundEditText(key), locale: Locale.current, arguments: arguments)
}

extension SoundEditWindow.Point {
    var label: String {
        switch self {
        case .start: soundEditText("Start")
        case .end: soundEditText("End")
        case .fadeIn: soundEditText("Fade in")
        case .fadeOut: soundEditText("Fade out")
        }
    }
}

extension SoundRegion.Mode {
    var title: String {
        switch self {
        case .keep: soundEditText("Keep")
        case .cut: soundEditText("Cut out")
        case .mute: soundEditText("Silence")
        }
    }

    var summary: String {
        switch self {
        case .keep: soundEditText("Only the selected part goes into the copy.")
        case .cut: soundEditText("Remove the selection and join its neighbours. A hard cut may click.")
        case .mute: soundEditText("Replace the selection with silence and keep the original duration.")
        }
    }
}

/// The bars use the maximum of every intersected source bin. The position
/// readout and edits use the file's native frame count, independent of bins.
@MainActor
struct SoundEditWaveform: View {
    private typealias Point = SoundEditWindow.Point
    let recording: SoundConversionEngine.Recording
    @Binding var settings: SoundEditSettings
    @Binding var window: SoundEditWindow
    @Binding var active: SoundEditWindow.Point
    @ObservedObject var player: SoundShelfPlayer
    let commit: () -> Void
    @Environment(\.editorPalette) private var palette
    private enum Stroke {
        case scroll
        case trim(Point, Range<Int64>)
    }
    @State private var stroke: Stroke?
    @GestureState private var tracking = false

    private var selection: Range<Int64> { settings.selection }
    private var accent: Color { settings.mode == .keep ? palette.mint : .orange }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { area in
                let width = max(1, area.size.width)
                let origin = area.frame(in: .global).minX
                let left = width * window.fraction(selection.lowerBound)
                let right = width * window.fraction(selection.upperBound)
                let bounds = window.visible.lowerBound...window.visible.upperBound
                ZStack(alignment: .leading) {
                    Rectangle().fill(palette.raised)
                    Rectangle().fill(accent.opacity(0.13)).frame(width: max(0, right - left)).offset(x: left)
                    bars
                    if bounds.contains(selection.lowerBound) { handle(at: left, first: true, width: width) }
                    if bounds.contains(selection.upperBound) { handle(at: right, first: false, width: width) }
                    if player.id != nil {
                        TimelineView(.periodic(from: .now, by: 1.0 / 12)) { _ in
                            let frame = Int64((player.position * Double(recording.plan.sampleRate)).rounded())
                            if bounds.contains(frame) {
                                Rectangle().fill(Color.white).frame(width: 1.5)
                                    .offset(x: min(width - 1.5, width * window.fraction(frame)))
                            }
                        }.allowsHitTesting(false)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10, coordinateSpace: .global)
                        .updating($tracking) { _, flag, _ in flag = true }
                        .onChanged { drag in
                            move(drag, origin: origin, width: width)
                        }
                        .onEnded { _ in finishStroke() }
                )
                .onTapGesture { location in
                    guard let frame = window.frame(at: Double(location.x / width)) else { return }
                    active = window.closest(to: frame, in: selection, preferred: active)
                    if player.id != nil { player.seek(to: Double(frame) / Double(recording.plan.sampleRate)) }
                }
            }
            .frame(height: 106)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(soundEditText("Original waveform"))
            .accessibilityValue(soundEditFormat("%@ to %@ seconds", position(selection.lowerBound), position(selection.upperBound)))
            .accessibilityIdentifier("soundEdit.wave")
            HStack {
                Text(verbatim: position(window.visible.lowerBound))
                Spacer()
                Text(soundEditFormat("Selection · %@ s", position(selection.upperBound - selection.lowerBound)))
                    .foregroundStyle(accent).accessibilityIdentifier("soundEdit.duration")
                Spacer()
                Text(verbatim: position(window.visible.upperBound))
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button { window.setZoom(window.zoom / 2, around: active.position(settings)) } label: {
                    Image(systemName: "minus.magnifyingglass").frame(minWidth: 44, minHeight: 44)
                }.disabled(window.zoom <= 1).accessibilityLabel(soundEditText("Zoom out"))
                Button { window.setZoom(1, around: 0) } label: {
                    Text(verbatim: "\(window.zoom)×").font(.subheadline.monospacedDigit().bold()).frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(soundEditText("Fit entire sound"))
                Button { window.setZoom(window.zoom * 2, around: active.position(settings)) } label: {
                    Image(systemName: "plus.magnifyingglass").frame(minWidth: 44, minHeight: 44)
                }.disabled(window.zoom >= window.maximumZoom)
                    .accessibilityLabel(soundEditText("Zoom in")).accessibilityIdentifier("soundEdit.zoom")
                Spacer(minLength: 0)
                if window.maxOffset > 0 {
                    Slider(value: Binding(get: { Double(window.visible.lowerBound) },
                                          set: { window.pan(to: Int64($0.rounded())) }),
                           in: 0...Double(window.maxOffset))
                        .frame(maxWidth: 290, minHeight: 44)
                        .accessibilityLabel(soundEditText("Move visible range"))
                } else {
                    Button(soundEditText("Select all")) {
                        settings.selection = 0..<window.frames
                        commit()
                    }.frame(minHeight: 44).accessibilityIdentifier("soundEdit.all")
                }
            }
        }
        .tint(palette.mint)
        // A system interruption can cancel a drag without calling onEnded.
        .onChange(of: tracking) { _, value in if !value { finishStroke() } }
        .onDisappear { finishStroke() }
    }

    private func move(_ drag: DragGesture.Value, origin: CGFloat, width: CGFloat) {
        // Decide once on screen coordinates. The waveform may itself move
        // while the surrounding ScrollView tracks a vertical pan.
        if stroke == nil {
            let delta = drag.translation
            guard abs(delta.width) > abs(delta.height),
                  let down = window.frame(at: Double((drag.startLocation.x - origin) / width)) else {
                stroke = .scroll
                return
            }
            stroke = .trim(window.closest(to: down, in: selection, preferred: active), selection)
        }
        guard let stroke, case let .trim(handle, _) = stroke,
              let position = window.frame(at: Double((drag.location.x - origin) / width)),
              let limits = handle.limits(settings, frames: window.frames) else { return }
        let frame = min(limits.upperBound, max(limits.lowerBound, position))
        guard let value = handle.setting(frame, in: settings, frames: window.frames) else { return }
        active = handle
        if settings != value { settings = value }
    }

    private func finishStroke() {
        guard let finished = stroke else { return }
        stroke = nil
        guard case let .trim(_, initial) = finished, selection != initial else { return }
        commit()
    }

    private func position(_ frame: Int64) -> String {
        SoundRegion.seconds(frame, rate: recording.plan.sampleRate)
    }

    private func handle(at x: CGFloat, first: Bool, width: CGFloat) -> some View {
        let emphasized = active == (first ? .start : .end)
        let size: CGFloat = emphasized ? 3 : 2
        return Rectangle().fill(accent).frame(width: size)
            .overlay(alignment: first ? .top : .bottom) {
                RoundedRectangle(cornerRadius: 3).fill(accent)
                    .frame(width: 14, height: 14).offset(x: first ? 5 : -5)
            }
            .offset(x: max(0, min(width - size, x - size / 2)))
    }

    private var bars: some View {
        let values = recording.waveform
        let draw = accent
        let start = Double(window.visible.lowerBound) / Double(window.frames)
        let scale = Double(window.visible.count) / Double(window.frames)
        let left = window.fraction(selection.lowerBound)
        let right = window.fraction(selection.upperBound)
        return Canvas { context, size in
            guard size.width > 0, !values.isEmpty else { return }
            let count = max(1, min(2_048, Int(size.width / 2)))
            let width = size.width / CGFloat(count)
            let mid = size.height / 2
            var selected = Path(), other = Path()
            for column in 0..<count {
                let fraction = Double(column) / Double(count)
                let first = min(values.count - 1, Int((start + scale * fraction) * Double(values.count)))
                let limit = min(values.count, Int(ceil((start + scale * Double(column + 1) / Double(count)) * Double(values.count))))
                let peak = values[first..<max(first + 1, limit)].max() ?? 0
                let height = max(CGFloat(0.65), (mid - 7) * min(1, CGFloat(peak)))
                let bar = CGRect(x: CGFloat(column) * width, y: mid - height,
                                 width: max(1, width - 0.6), height: 2 * height)
                if fraction >= left && fraction < right { selected.addRect(bar) }
                else { other.addRect(bar) }
            }
            context.fill(other, with: .color(.secondary.opacity(0.65)))
            context.fill(selected, with: .color(draw))
        }.allowsHitTesting(false)
    }
}
