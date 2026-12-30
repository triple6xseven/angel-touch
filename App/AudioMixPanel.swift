import SwiftUI
import EditingCore

struct AudioMixRequest: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

/// The graph is the actual gain envelope, not a decoded audio waveform.
/// A trimmed/split clip can display a middle portion of its original ramp.
private struct GainCurve: View {
    @Environment(\.editorPalette) private var palette
    let title: String
    let clip: Clip
    let envelope: ClipAudioEnvelope?
    let accent: Color

    private struct Sample {
        let fraction: Double
        let gain: Double
    }

    private var points: [Sample] {
        let start = clip.sourceStartTicks
        let duration = clip.sourceDurationTicks
        let (end, overflow) = start.addingReportingOverflow(duration)
        guard start >= 0, duration > 0, !overflow else { return [] }
        var ticks = [start, end]
        if let envelope {
            ticks.append(contentsOf: envelope.breakpointTicks.filter { $0 > start && $0 < end })
        }
        return Set(ticks).sorted().map { tick in
            Sample(fraction: Double(tick - start) / Double(duration),
                   gain: envelope?.gain(atExactSourceTick: tick) ?? 1)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer(minLength: 4)
                Text("\(envelope?.gainPercent ?? 100)% base").font(.caption.monospacedDigit())
                    .foregroundStyle(accent)
            }
            HStack(spacing: 5) {
                VStack {
                    Text("100%").font(.caption2.monospacedDigit())
                    Spacer(minLength: 0)
                    Text("0%").font(.caption2.monospacedDigit())
                }.foregroundStyle(.secondary)
                Canvas { context, size in
                    guard size.width > 2, size.height > 4 else { return }
                    let data = points
                    guard let first = data.first, let last = data.last else { return }
                    let top: CGFloat = 2, bottom = size.height - 2
                    func point(_ sample: Sample) -> CGPoint {
                        CGPoint(x: CGFloat(max(0, min(1, sample.fraction))) * size.width,
                                y: bottom - CGFloat(max(0, min(1, sample.gain))) * (bottom - top))
                    }
                    var grid = Path()
                    for proportion in [CGFloat.zero, 0.5, 1] {
                        let y = top + (bottom - top) * proportion
                        grid.move(to: CGPoint(x: 0, y: y))
                        grid.addLine(to: CGPoint(x: size.width, y: y))
                    }
                    context.stroke(grid, with: .color(palette.hairline), lineWidth: 1)
                    var curve = Path()
                    curve.move(to: point(first))
                    for sample in data.dropFirst() { curve.addLine(to: point(sample)) }
                    var area = curve
                    area.addLine(to: CGPoint(x: point(last).x, y: bottom))
                    area.addLine(to: CGPoint(x: point(first).x, y: bottom))
                    area.closeSubpath()
                    context.fill(area, with: .color(accent.opacity(0.13)))
                    context.stroke(curve, with: .color(accent), lineWidth: 2)
                    for sample in data {
                        let p = point(sample)
                        context.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)),
                                     with: .color(accent))
                    }
                }.frame(height: 75)
                    .padding(.horizontal, 3)
                    .background(palette.ground, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel("Gain curve over the selected source clip")
                    .accessibilityValue(accessibilityCurve)
            }.frame(height: 75)
            HStack {
                Text("Clip start")
                Spacer()
                Text("Clip end")
            }.font(.caption2).foregroundStyle(.secondary)
        }.padding(11).background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var accessibilityCurve: String {
        let data = points
        guard let first = data.first, let last = data.last,
              let peakGain = data.map(\.gain).max() else { return "Unavailable" }
        let start = Int((first.gain * 100).rounded())
        let peak = Int((peakGain * 100).rounded())
        let end = Int((last.gain * 100).rounded())
        return "Starts at \(start) percent, peaks at \(peak) percent, ends at \(end) percent"
    }
}

struct AudioMixPanel: View {
    @Environment(\.editorPalette) private var palette
    private enum Fade: Equatable { case fadeIn, fadeOut }
    let request: AudioMixRequest
    let apply: (Int, Int64, Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var gainPercent: Int
    @State private var fadeInTicks: Int64
    @State private var fadeOutTicks: Int64
    @State private var lastAudibleGain: Int
    @State private var edited = false

    init(request: AudioMixRequest, apply: @escaping (Int, Int64, Int64) -> Void) {
        self.request = request
        self.apply = apply
        let clip = request.clip
        let existing = clip.audioEnvelope
        let gain = existing?.gainPercent ?? 100
        // New fades are clip-relative. For an inherited source-anchored
        // envelope, show the currently retained ramp spans as draft lengths,
        // never as a claim that the resulting draft is its current curve.
        let fades = Self.overlapFades(clip: clip, existing: existing)
        _gainPercent = State(initialValue: gain)
        _fadeInTicks = State(initialValue: fades.0)
        _fadeOutTicks = State(initialValue: fades.1)
        _lastAudibleGain = State(initialValue: gain > 0 ? gain : 100)
    }

    private var clip: Clip { request.clip }
    private var duration: Int64 { max(0, clip.sourceDurationTicks) }
    private var inherited: Bool {
        guard let envelope = clip.audioEnvelope else { return false }
        return envelope.sourceStartTicks != clip.sourceStartTicks ||
            envelope.sourceDurationTicks != clip.sourceDurationTicks
    }
    private var draftEnvelope: ClipAudioEnvelope? {
        ClipAudioEnvelope(sourceStartTicks: clip.sourceStartTicks, sourceDurationTicks: duration,
                          gainPercent: gainPercent, fadeInTicks: fadeInTicks, fadeOutTicks: fadeOutTicks)
    }
    private var canApply: Bool {
        guard edited, let draft = draftEnvelope else { return false }
        if inherited { return true }
        if let old = clip.audioEnvelope { return draft != old }
        return gainPercent != 100 || fadeInTicks != 0 || fadeOutTicks != 0
    }

    private static func overlapFades(clip: Clip, existing: ClipAudioEnvelope?) -> (Int64, Int64) {
        guard let existing, clip.sourceStartTicks >= 0, clip.sourceDurationTicks > 0 else { return (0, 0) }
        let (end, clipOverflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        let (anchorEnd, anchorOverflow) = existing.sourceStartTicks.addingReportingOverflow(existing.sourceDurationTicks)
        let (inEnd, fadeOverflow) = existing.sourceStartTicks.addingReportingOverflow(existing.fadeInTicks)
        guard !clipOverflow, !anchorOverflow, !fadeOverflow else { return (0, 0) }
        let left = max(0, min(end, inEnd) - max(clip.sourceStartTicks, existing.sourceStartTicks))
        let right = max(0, min(end, anchorEnd) - max(clip.sourceStartTicks, anchorEnd - existing.fadeOutTicks))
        // Intersected nonoverlapping ramps cannot exceed the clip length.
        let a = min(clip.sourceDurationTicks, left)
        return (a, min(clip.sourceDurationTicks - a, right))
    }

    private func durationLabel(_ ticks: Int64) -> String {
        let unit = Int64(Project.timescale)
        let seconds = ticks / unit
        let millis = (ticks % unit) * 1000 / unit
        return String(format: "%lld.%03lld s", seconds, millis)
    }

    private func setGain(_ value: Int) {
        gainPercent = min(100, max(0, value))
        if gainPercent > 0 { lastAudibleGain = gainPercent }
        edited = true
    }

    private func resetUnity() {
        gainPercent = 100
        lastAudibleGain = 100
        fadeInTicks = 0
        fadeOutTicks = 0
        edited = true
    }

    private func ticks(_ side: Fade) -> Int64 { side == .fadeIn ? fadeInTicks : fadeOutTicks }
    private func maximum(_ side: Fade) -> Int64 {
        max(0, duration - (side == .fadeIn ? fadeOutTicks : fadeInTicks))
    }
    private func setFade(_ value: Int64, side: Fade) {
        let bounded = max(0, min(maximum(side), value))
        if side == .fadeIn { fadeInTicks = bounded } else { fadeOutTicks = bounded }
        edited = true
    }
    private func fadeFraction(_ side: Fade) -> Binding<Double> {
        Binding {
            let limit = maximum(side)
            return limit > 0 ? Double(ticks(side)) / Double(limit) : 0
        } set: { fraction in
            let limit = maximum(side)
            guard fraction.isFinite, limit > 0 else { return }
            if fraction <= 0 { setFade(0, side: side); return }
            if fraction >= 1 { setFade(limit, side: side); return }
            let scaled = (Double(limit) * fraction).rounded()
            let result = scaled >= Double(Int64.max) ? limit : Int64(scaled)
            setFade(result, side: side)
        }
    }
    private func nudge(_ side: Fade, increase: Bool) {
        let current = ticks(side)
        let step = Int64(Project.timescale) / 10
        if increase { setFade(current + min(step, maximum(side) - current), side: side) }
        else { setFade(current - min(step, current), side: side) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    sourceHeader
                    if inherited { inheritedCurve }
                    if let envelope = draftEnvelope {
                        GainCurve(title: inherited || edited ? "Draft volume envelope" : "Current volume envelope",
                                  clip: clip, envelope: envelope, accent: palette.mint)
                    } else {
                        Text("The proposed gain envelope is invalid. No changes can be applied.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    volumeControl
                    fadesControl
                    Button("Reset to unity · 100%, no fades") { resetUnity() }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .buttonStyle(.bordered)
                        .disabled(!inherited && gainPercent == 100 && fadeInTicks == 0 && fadeOutTicks == 0)
                    Text("The curves show gain, not recorded sound. Playback and MP4 export use the new mix after Apply; moving these controls does not change live audio.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: 680).frame(maxWidth: .infinity)
            }.background(palette.ground)
                .navigationTitle("Audio mix").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply") {
                            guard canApply else { return }
                            apply(gainPercent, fadeInTicks, fadeOutTicks)
                            dismiss()
                        }.disabled(!canApply)
                    }
                }
        }.presentationDetents([.large])
    }

    private var sourceHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(request.asset.filename, systemImage: request.asset.kind == .audio ? "waveform" : "film")
                .font(.headline.weight(.semibold)).lineLimit(1)
            Text("Selected clip · " + durationLabel(duration))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text("Volume and fades apply to this clip’s audio, if present.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var inheritedCurve: some View {
        VStack(alignment: .leading, spacing: 8) {
            GainCurve(title: "Current inherited envelope", clip: clip,
                      envelope: clip.audioEnvelope, accent: palette.lavender)
            Label("This clip preserves a gain envelope anchored to a different source interval. The draft uses any remaining ramp spans as starting values. Applying a mix here reanchors fades to the selected clip's own boundaries. Cancel keeps the current envelope.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
            Button("Use clip-relative fades") { edited = true }
                .font(.caption.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                .buttonStyle(.bordered).disabled(edited)
        }
    }

    private var volumeControl: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Base volume").font(.headline)
                Spacer(minLength: 6)
                Text("\(gainPercent)%").font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.mint)
            }
            HStack(spacing: 9) {
                Image(systemName: gainPercent == 0 ? "speaker.slash" : "speaker.wave.2")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                AdjustmentRuler(value: Binding(get: { Double(gainPercent) }, set: { value in
                    if value.isFinite { setGain(Int(min(100, max(0, value)).rounded())) }
                }), range: 0...100, step: 1, label: "Base volume")
                    .frame(minHeight: 44)
                    .accessibilityLabel("Base volume")
                    .accessibilityValue("\(gainPercent) percent")
                Button(gainPercent == 0 ? "Unmute" : "Mute") {
                    setGain(gainPercent == 0 ? lastAudibleGain : 0)
                }.font(.caption.weight(.semibold)).frame(minHeight: 44)
                    .buttonStyle(.bordered)
            }
        }.padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private var fadesControl: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Clip-relative fades").font(.headline)
            fadeRow(.fadeIn, title: "Fade in")
            Rectangle().fill(palette.hairline).frame(height: 1)
            fadeRow(.fadeOut, title: "Fade out")
            Text("Both fades share the selected clip length. Shorten one to lengthen the other. The ± controls change duration in 0.1 s steps.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func fadeRow(_ side: Fade, title: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(title).font(.subheadline.weight(.medium))
                Spacer(minLength: 3)
                Text(durationLabel(ticks(side))).font(.caption.monospacedDigit().weight(.medium))
                Button { nudge(side, increase: false) } label: {
                    Image(systemName: "minus.circle").frame(width: 44, height: 44)
                }.buttonStyle(.plain).disabled(ticks(side) == 0)
                    .accessibilityLabel("Shorten " + title.lowercased() + " by 0.1 seconds")
                Button { nudge(side, increase: true) } label: {
                    Image(systemName: "plus.circle").frame(width: 44, height: 44)
                }.buttonStyle(.plain).disabled(ticks(side) >= maximum(side))
                    .accessibilityLabel("Lengthen " + title.lowercased() + " by 0.1 seconds")
            }
            AdjustmentRuler(value: fadeFraction(side), range: 0...1, label: title + " duration")
                .frame(minHeight: 44)
                .disabled(maximum(side) == 0)
                .accessibilityLabel(title + " duration")
                .accessibilityValue(durationLabel(ticks(side)))
            Text("Maximum " + durationLabel(maximum(side)))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}
