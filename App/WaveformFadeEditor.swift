// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Both the controls and VoiceOver report source ticks. Playback time can
/// differ across a speed change even for two fades of equal source length.
struct AudioMixText {
    let locale: Locale

    func callAsFunction(_ english: String, _ russian: String) -> String {
        locale.language.languageCode?.identifier == "ru" ? russian : english
    }

    func title(_ side: WaveformFadePlan.Side) -> String {
        side == .fadeIn ? self("Fade in", "Нарастание") : self("Fade out", "Затухание")
    }

    func time(_ ticks: Int64) -> String {
        let scale = Int64(Project.timescale)
        let millis = (ticks % scale * 1000 + scale / 2) / scale
        return String(ticks / scale) + (locale.decimalSeparator ?? ".")
            + String(format: "%03lld", millis) + self(" s", " с")
    }

    func duration(_ ticks: Int64) -> String {
        time(ticks) + self(ticks == 1 ? " · 1 tick" : " · \(ticks) ticks", " · тиков \(ticks)")
    }

    func volume(_ plan: WaveformFadePlan) -> String {
        let level = plan.gainDecibels
        let db = level.isFinite ? level.formatted(.number.locale(locale).precision(.fractionLength(2))) : "−∞"
        return "\(plan.draft.gainPercent)%  ·  " + db + self(" dB", " дБ")
    }
}

struct WaveformFadeEditor: View {
    private typealias Side = WaveformFadePlan.Side
    @Environment(\.editorPalette) private var palette
    @Environment(\.locale) private var locale
    let asset: MediaAsset
    let clip: Clip
    let plan: WaveformFadePlan
    let onDrag: (WaveformFadePlan.Side, Double) -> Void
    let onStep: (WaveformFadePlan.Side, Int64) -> Void

    private var words: AudioMixText { AudioMixText(locale: locale) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let map = plan.map
            Text(words("Timeline", "Таймлайн") + "  " + words.time(map.timelineStart) + " – " + words.time(map.timelineEnd))
                .font(.subheadline.monospacedDigit().weight(.medium))
                .accessibilityIdentifier("audio.mix.timeline")
            Text(words("Source", "Исходник") + "  " + words.time(map.sourceStart) + " – " + words.time(map.sourceEnd))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .accessibilityIdentifier("audio.mix.source")
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    TimelineWaveform(asset: asset, clip: clip,
                                     visibleTicks: map.timelineStart..<map.timelineEnd,
                                     tint: palette.lavender)
                        .padding(.vertical, 28)
                    curves
                    handle(.fadeIn, size: proxy.size)
                    handle(.fadeOut, size: proxy.size)
                }
            }
            .frame(height: 154)
            .background(palette.ground, in: RoundedRectangle(cornerRadius: 10))
            let from = words.time(map.timelineStart + plan.timelineTicks(.fadeIn))
            let to = words.time(map.timelineEnd - plan.timelineTicks(.fadeOut))
            Text(words("Between fades on timeline", "Между переходами на таймлайне") + "  " + from + " – " + to)
                .font(.caption.monospacedDigit().weight(.medium))
                .accessibilityIdentifier("audio.mix.interval")
            Text(words("Drag the arrows to set fades. The solid line shows gain.",
                       "Перетаскивайте стрелки для настройки переходов. Сплошная линия показывает громкость."))
                .font(.caption).foregroundStyle(palette.mint)
            if plan.hasChanges {
                Text(words("Dashed line · saved gain", "Штриховая линия · сохранённая громкость"))
                    .font(.caption).accessibilityIdentifier("audio.mix.saved")
            }
            Text(words("Waveform before gain. Dots mark gaps in the measurement.",
                       "Волна до регулировки громкости. Точками отмечены участки без замеров."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var curves: some View {
        let draft = plan.draftCurve
        let saved = plan.hasChanges ? plan.savedCurve : []
        let color = palette.mint
        let left = CGFloat(plan.fraction(.fadeIn))
        let right = CGFloat(plan.fraction(.fadeOut))
        return Canvas { context, size in
            let top: CGFloat = 28, bottom = size.height - top
            func line(_ points: [WaveformFadePlan.Point]) -> Path {
                var path = Path()
                for (index, point) in points.enumerated() {
                    let p = CGPoint(x: CGFloat(point.fraction) * size.width,
                                    y: bottom - CGFloat(point.gain) * (bottom - top))
                    if index == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                return path
            }
            let start = size.width * left, end = size.width * right
            for range in [CGFloat.zero...start, end...size.width] {
                let box = CGRect(x: range.lowerBound, y: top,
                                 width: range.upperBound - range.lowerBound, height: bottom - top)
                context.fill(Path(box), with: .color(color.opacity(0.10)))
            }
            var guides = Path()
            for x in [start, end] {
                guides.move(to: CGPoint(x: x, y: 22))
                guides.addLine(to: CGPoint(x: x, y: size.height - 22))
            }
            context.stroke(guides, with: .color(color.opacity(0.75)), lineWidth: 1.5)
            context.stroke(line(draft), with: .color(color), lineWidth: 3)
            if !saved.isEmpty {
                context.stroke(line(saved), with: .color(.white),
                               style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Gain curve over the selected source clip")
        .accessibilityValue(summary(draft, saved: saved))
        .accessibilityIdentifier("audio.mix.waveform")
    }

    private func summary(_ draft: [WaveformFadePlan.Point], saved: [WaveformFadePlan.Point]) -> String {
        func levels(_ points: [WaveformFadePlan.Point]) -> String {
            let values = [points.first?.gain, points.map(\.gain).max(), points.last?.gain]
            return values.compactMap { $0 }.map { "\(Int(($0 * 100).rounded()))%" }.joined(separator: ", ")
        }
        let current = words("Start, peak, end. ", "Начало, максимум, конец. ") + levels(draft)
        return saved.isEmpty ? current : current + words(". Saved. ", ". Сохранено. ") + levels(saved)
    }

    private func handle(_ side: Side, size: CGSize) -> some View {
        let fraction = plan.fraction(side)
        let x = min(max(22, size.width * CGFloat(fraction)), max(22, size.width - 22))
        return FadeHandle(side: side, fraction: fraction, width: size.width,
                          color: palette.mint, move: { onDrag(side, $0) })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(words.title(side))
            .accessibilityValue(words.duration(plan.length(side)))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: onStep(side, 1)
                case .decrement: onStep(side, -1)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("audio.mix." + side.rawValue + ".handle")
            .position(x: x, y: side == .fadeIn ? 22 : size.height - 22)
    }

    /// Separate rows remain independently draggable when the two fades meet.
    /// Use translation from the initial boundary, so grabbing an inset handle
    /// at either end doesn't jump the edit to the finger's contact point.
    private struct FadeHandle: View {
        let side: Side
        let fraction: Double
        let width: CGFloat
        let color: Color
        let move: (Double) -> Void
        @GestureState private var anchor: Double? = nil

        var body: some View {
            Image(systemName: side == .fadeIn ? "arrow.up.right" : "arrow.down.right")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 32, height: 32)
                .background(color, in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .hoverEffect(.lift)
                .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                    .updating($anchor) { _, origin, _ in
                        if origin == nil { origin = fraction }
                    }
                    .onChanged { value in
                        guard width > 0 else { return }
                        move((anchor ?? fraction) + Double(value.translation.width / width))
                    })
        }
    }
}
