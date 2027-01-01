import SwiftUI
import EditingCore

/// Ordered local effect draft. Every control updates only the draft; one
/// Apply commits the stack as one undoable edit, and Cancel discards it.
struct TimedPicturePanel: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    let request: ColorGradeRequest
    let apply: ([TimedPictureEffect]) -> Void
    @State private var draft: [TimedPictureEffect]
    @State private var selected = 0

    init(request: ColorGradeRequest, apply: @escaping ([TimedPictureEffect]) -> Void) {
        self.request = request; self.apply = apply
        var effects = request.clip.pictureEffects
        if effects.isEmpty, let first = TimedPictureEffect(intensityPercent: 55, envelope: .steady,
                sourceStart: request.clip.sourceStartTicks, sourceDuration: request.clip.sourceDurationTicks) {
            effects = [first]
        }
        _draft = State(initialValue: effects)
    }

    private var current: TimedPictureEffect? { draft.indices.contains(selected) ? draft[selected] : nil }
    private var addStyles: [TimedPictureEffect.Style] {
        draft.count < TimedPictureEffect.maximumStackCount ? TimedPictureEffect.availableStyles(in: draft) : []
    }
    private var replacementStyles: [TimedPictureEffect.Style] {
        TimedPictureEffect.availableStyles(in: draft.enumerated().filter { $0.offset != selected }.map(\.element))
    }

    private func title(_ style: TimedPictureEffect.Style) -> LocalizedStringKey {
        switch style {
        case .cinematicGlow: "Cinematic glow"
        case .rgbSplit: "RGB split"
        case .cameraShake: "Camera shake"
        case .cameraMotionBlur: "Camera motion blur"
        case .filmGrain: "Film grain"
        case .lensVignette: "Lens vignette"
        case .tiltShift: "Tilt shift"
        }
    }
    private func detail(_ style: TimedPictureEffect.Style) -> LocalizedStringKey {
        switch style {
        case .cinematicGlow: "Soft highlight bloom, rendered in the actual video."
        case .rgbSplit: "Subtle chromatic separation or a strong digital glitch."
        case .cameraShake: "Source-timed movement with a small automatic zoom to cover the edges."
        case .cameraMotionBlur: "Motion from the editor camera, sampled through a short shutter. Does not detect moving objects."
        case .filmGrain: "Animated monochrome film texture that follows source time."
        case .lensVignette: "Darken the edges of the selected picture while keeping the center clear."
        case .tiltShift: "Keep a horizontal focus band sharp and soften the foreground and background. Artistic blur, not estimated depth."
        }
    }
    private func update(style: TimedPictureEffect.Style? = nil, strength: Int? = nil,
                        envelope: TimedPictureEffect.Envelope? = nil, points: [Int]? = nil,
                        keyframes: EffectKeyframeCurve? = nil, reanchor: Bool = false) {
        guard let old = current else { return }
        let mode = envelope ?? old.envelope
        guard let revised = TimedPictureEffect(style: style ?? old.style,
            intensityPercent: strength ?? old.intensityPercent, envelope: mode,
            sourceStart: reanchor ? request.clip.sourceStartTicks : old.sourceStart,
            sourceDuration: reanchor ? request.clip.sourceDurationTicks : old.sourceDuration,
            controlPoints: mode == .custom ? points ?? old.controlPoints ?? TimedPictureEffect.defaultControlPoints : nil,
            keyframeCurve: mode == .keyframes ? keyframes ?? old.editableKeyframes : nil)
        else { return }
        var candidate = draft
        candidate[selected] = revised
        if TimedPictureEffect.acceptsStack(candidate) { draft = candidate }
    }
    private func add(_ style: TimedPictureEffect.Style) {
        guard addStyles.contains(style), let effect = TimedPictureEffect(style: style,
            intensityPercent: 55, envelope: .steady, sourceStart: request.clip.sourceStartTicks,
            sourceDuration: request.clip.sourceDurationTicks) else { return }
        draft.append(effect); selected = draft.count - 1
    }
    private func move(_ step: Int) {
        let target = selected + step
        guard draft.indices.contains(selected), draft.indices.contains(target) else { return }
        draft.swapAt(selected, target); selected = target
    }
    private func remove() {
        guard draft.indices.contains(selected) else { return }
        draft.remove(at: selected)
        selected = min(selected, max(0, draft.count - 1))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    stackControls
                    if let effect = current {
                        effectControls(effect)
                    } else {
                        Text("No effects selected. Add an effect, or Apply to clear this clip.")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("Effects render from top to bottom. Each follows source time through cuts and speed changes. Apply to the selected clip, then play the actual preview.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: 560).frame(maxWidth: .infinity)
            }.background(palette.ground.ignoresSafeArea())
                .navigationTitle("Video effects")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Apply") {
                            guard TimedPictureEffect.acceptsStack(draft) else { return }
                            apply(draft); dismiss()
                        }.fontWeight(.semibold)
                    }
                }
        }.presentationDetents([.medium, .large])
    }

    private var stackControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Effect stack").font(.headline)
                Text("\(draft.count)/\(TimedPictureEffect.maximumStackCount)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    ForEach(addStyles, id: \.self) { style in
                        Button { add(style) } label: { Text(title(style)) }
                    }
                } label: { Label("Add effect", systemImage: "plus.circle.fill").font(.subheadline.weight(.semibold)) }
                    .disabled(addStyles.isEmpty)
            }
            ForEach(draft.indices, id: \.self) { index in
                Button {
                    selected = index
                } label: {
                    HStack {
                        Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Text(title(draft[index].style)).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("\(draft[index].intensityPercent)%").font(.caption.monospacedDigit())
                        Image(systemName: selected == index ? "checkmark.circle.fill" : "circle")
                    }.padding(10)
                        .foregroundStyle(selected == index ? palette.mint : Color.primary)
                        .background(palette.raised, in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
                 .accessibilityAddTraits(selected == index ? .isSelected : [])
            }
            if current != nil {
                HStack {
                    Button { move(-1) } label: { Label("Move earlier", systemImage: "arrow.up") }
                        .disabled(selected == 0)
                    Button { move(1) } label: { Label("Move later", systemImage: "arrow.down") }
                        .disabled(selected == draft.count - 1)
                    Spacer(minLength: 0)
                    Button(role: .destructive) { remove() } label: { Label("Remove effect", systemImage: "trash") }
                }.font(.caption.weight(.semibold)).labelStyle(.iconOnly)
            }
        }
    }

    private func effectControls(_ effect: TimedPictureEffect) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "sparkles").font(.title2.weight(.semibold)).foregroundStyle(palette.mint)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(effect.style)).font(.headline)
                    Text(detail(effect.style)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Picker("Effect", selection: Binding(get: { current?.style ?? effect.style }, set: { update(style: $0) })) {
                ForEach(replacementStyles, id: \.self) { style in Text(title(style)).tag(style) }
            }.pickerStyle(.menu)
            Picker("Envelope", selection: Binding(get: { current?.envelope ?? effect.envelope }, set: { update(envelope: $0) })) {
                Text("Steady").tag(TimedPictureEffect.Envelope.steady)
                Text("Breathe").tag(TimedPictureEffect.Envelope.breathe)
                Text("Curve").tag(TimedPictureEffect.Envelope.custom)
                Text("Keys").tag(TimedPictureEffect.Envelope.keyframes)
            }.pickerStyle(.segmented)
            HStack {
                Text("Strength").font(.subheadline.weight(.semibold))
                AdjustmentRuler(value: Binding(get: { Double(current?.intensityPercent ?? effect.intensityPercent) },
                                      set: { update(strength: Int($0)) }), range: 1...100, step: 1, label: "Effect strength")
                    .accessibilityLabel("Effect strength")
                Text("\(effect.intensityPercent)%").font(.caption.monospacedDigit()).frame(minWidth: 42, alignment: .trailing)
            }
            if let curve = effect.keyframeCurve {
                EffectKeyframeEditor(curve: curve) { update(keyframes: $0) }
                    .id(selected)
            } else {
                // Diagram of the renderer's real envelope, not a purported preview.
            GeometryReader { proxy in
                Path { path in
                    for i in 0...100 {
                        let t = Double(i) / 100
                        let v = TimedPictureEffect.multiplier(envelope: effect.envelope, progress: t, controlPoints: effect.controlPoints)
                        let point = CGPoint(x: proxy.size.width * CGFloat(t),
                            y: proxy.size.height * CGFloat(1 - v * Double(effect.intensityPercent) / 100))
                        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                }.stroke(palette.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }.frame(height: effect.envelope == .custom ? 64 : 32).padding(10)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            }
            if let points = effect.controlPoints {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Source curve").font(.subheadline.weight(.semibold))
                    ForEach(0..<TimedPictureEffect.controlPointCount, id: \.self) { i in
                        HStack {
                            Text("\(i * 25)%").font(.caption.monospacedDigit()).frame(width: 42, alignment: .leading)
                            AdjustmentRuler(value: Binding(get: { Double(current?.controlPoints?[i] ?? points[i]) },
                                set: { newValue in
                                    guard var values = current?.controlPoints else { return }
                                    values[i] = Int(newValue); update(points: values)
                                }), range: 0...100, step: 1, label: "Curve point \(i + 1)")
                                .accessibilityLabel(Text("Curve point \(i + 1)"))
                            Text("\(points[i])%").font(.caption.monospacedDigit()).frame(width: 42, alignment: .trailing)
                        }
                    }
                    Button("Reset curve") { update(points: TimedPictureEffect.defaultControlPoints) }.font(.caption.weight(.semibold))
                }
            }
            if effect.sourceStart != request.clip.sourceStartTicks || effect.sourceDuration != request.clip.sourceDurationTicks {
                Button("Reanchor to selected clip") { update(reanchor: true) }
                Text("Keep the original source curve after a cut, or explicitly restart it over this clip.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if effect.style == .cameraShake || effect.style == .cameraMotionBlur {
                Text("At full strength the camera zooms up to 1.066×, reducing the visible source span by about 6.2%.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
