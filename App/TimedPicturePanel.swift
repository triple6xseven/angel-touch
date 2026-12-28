import SwiftUI
import EditingCore

/// Compact editor for the first reusable timed effect. A single Apply is
/// one undo step; the timeline/player only change after actual commit.
struct TimedPicturePanel: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let request: ColorGradeRequest
    let apply: (TimedPictureEffect?) -> Void
    @State private var style: TimedPictureEffect.Style
    @State private var intensity: Double
    @State private var envelope: TimedPictureEffect.Envelope
    @State private var points: [Int]
    @State private var reanchor = false

    init(request: ColorGradeRequest, apply: @escaping (TimedPictureEffect?) -> Void) {
        self.request = request; self.apply = apply
        _style = State(initialValue: request.clip.pictureEffect?.style ?? .cinematicGlow)
        _intensity = State(initialValue: Double(request.clip.pictureEffect?.intensityPercent ?? 55))
        _envelope = State(initialValue: request.clip.pictureEffect?.envelope ?? .steady)
        _points = State(initialValue: request.clip.pictureEffect?.controlPoints ?? TimedPictureEffect.defaultControlPoints)
    }

    private var retainsAnchor: Bool {
        guard let old = request.clip.pictureEffect else { return false }
        return old.sourceStart != request.clip.sourceStartTicks || old.sourceDuration != request.clip.sourceDurationTicks
    }

    private var styleTitle: LocalizedStringKey {
        switch style {
        case .cinematicGlow: "Cinematic glow"
        case .rgbSplit: "RGB split"
        case .cameraShake: "Camera shake"
        case .cameraMotionBlur: "Camera motion blur"
        case .filmGrain: "Film grain"
        }
    }
    private var styleDetail: LocalizedStringKey {
        switch style {
        case .cinematicGlow: "Soft highlight bloom, rendered in the actual video."
        case .rgbSplit: "Subtle chromatic separation or a strong digital glitch."
        case .cameraShake: "Source-timed movement with a small automatic zoom to cover the edges."
        case .cameraMotionBlur: "Motion from the editor camera, sampled through a short shutter. Does not detect moving objects."
        case .filmGrain: "Animated monochrome film texture that follows source time."
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles").font(.title2.weight(.semibold))
                            .foregroundStyle(palette.mint)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(styleTitle).font(.headline)
                            Text(styleDetail)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    Picker("Effect", selection: $style) {
                        Text("Glow").tag(TimedPictureEffect.Style.cinematicGlow)
                        Text("RGB split").tag(TimedPictureEffect.Style.rgbSplit)
                        Text("Shake").tag(TimedPictureEffect.Style.cameraShake)
                        Text("Blur").tag(TimedPictureEffect.Style.cameraMotionBlur)
                        Text("Film grain").tag(TimedPictureEffect.Style.filmGrain)
                    }.pickerStyle(.menu)
                    Picker("Envelope", selection: $envelope) {
                        Text("Steady").tag(TimedPictureEffect.Envelope.steady)
                        Text("Breathe").tag(TimedPictureEffect.Envelope.breathe)
                        Text("Curve").tag(TimedPictureEffect.Envelope.custom)
                    }.pickerStyle(.segmented)
                    HStack {
                        Text("Strength").font(.subheadline.weight(.semibold))
                        Slider(value: $intensity, in: 1...100, step: 1)
                            .accessibilityLabel("Effect strength")
                        Text("\(Int(intensity))%").font(.caption.monospacedDigit()).frame(minWidth: 42, alignment: .trailing)
                    }
                    // Diagram of the real envelope, not a purported preview.
                    GeometryReader { proxy in
                        Path { path in
                            let width = proxy.size.width, height = proxy.size.height
                            for i in 0...100 {
                                let t = Double(i) / 100
                                let v = TimedPictureEffect.multiplier(envelope: envelope, progress: t,
                                                                      controlPoints: envelope == .custom ? points : nil)
                                let point = CGPoint(x: width * CGFloat(t),
                                                    y: height * CGFloat(1 - v * intensity / 100))
                                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                            }
                        }.stroke(palette.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    }.frame(height: envelope == .custom ? 64 : 32).padding(10)
                        .background(palette.raised, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    if envelope == .custom {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Source curve").font(.subheadline.weight(.semibold))
                            ForEach(0..<TimedPictureEffect.controlPointCount, id: \.self) { i in
                                HStack {
                                    Text("\(i * 25)%").font(.caption.monospacedDigit()).frame(width: 42, alignment: .leading)
                                    Slider(value: Binding(get: { Double(points[i]) },
                                        set: { points[i] = Int($0) }), in: 0...100, step: 1)
                                        .accessibilityLabel(Text("Curve point \(i + 1)"))
                                    Text("\(points[i])%").font(.caption.monospacedDigit()).frame(width: 42, alignment: .trailing)
                                }
                            }
                            Button("Reset curve") { points = TimedPictureEffect.defaultControlPoints }
                                .font(.caption.weight(.semibold))
                        }
                    }
                    if retainsAnchor {
                        Toggle("Reanchor to selected clip", isOn: $reanchor)
                        Text("Keep the original source curve after a cut, or explicitly restart it over this clip.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if style == .cameraShake || style == .cameraMotionBlur {
                        Text("At full strength the camera zooms up to 1.066×, reducing the visible source span by about 6.2%.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("The effect follows source time through cuts and speed changes. Apply to the selected clip, then play the actual preview.")
                        .font(.caption).foregroundStyle(.secondary)
                    if request.clip.pictureEffect != nil {
                        Button(role: .destructive) { apply(nil); dismiss() } label: {
                            Label("Remove effect", systemImage: "xmark.circle")
                        }
                    }
                }.padding(16).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }.background(palette.ground.ignoresSafeArea())
                .navigationTitle("Video effects")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply") {
                            guard let effect = TimedPictureEffect(style: style, intensityPercent: Int(intensity), envelope: envelope,
                                sourceStart: reanchor ? request.clip.sourceStartTicks : request.clip.pictureEffect?.sourceStart ?? request.clip.sourceStartTicks,
                                sourceDuration: reanchor ? request.clip.sourceDurationTicks : request.clip.pictureEffect?.sourceDuration ?? request.clip.sourceDurationTicks,
                                controlPoints: envelope == .custom ? points : nil)
                            else { return }
                            apply(effect); dismiss()
                        }.fontWeight(.semibold)
                    }
                }
        }.presentationDetents([.medium, .large])
    }
}
