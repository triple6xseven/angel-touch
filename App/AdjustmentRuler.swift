import SwiftUI
import UIKit
import QuartzCore
import EditingCore

/// Native horizontal ruler. UIKit decides axis intent before starting
/// a change so vertical gestures can still scroll a containing inspector.
struct AdjustmentRuler: View {
    static let hapticsKey = "angel.adjustment.haptics.v1"
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    @Environment(\.isEnabled) private var enabled
    @AppStorage(AdjustmentRulerPreference.storageKey) private var precisionEnabled =
        AdjustmentRulerPreference.defaultEnabled
    @AppStorage(AdjustmentRuler.hapticsKey) private var haptics = true
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var neutral: Double? = nil
    let label: String
    var onEditingChanged: (Bool) -> Void = { _ in }

    var body: some View {
        if precisionEnabled, let scale = AdjustmentRulerScale(range: range, step: step, neutral: neutral),
           !typeSize.isAccessibilitySize, direction == .leftToRight {
            NativeRuler(value: $value, scale: scale, label: NSLocalizedString(label, comment: ""),
                        enabled: enabled, haptics: haptics, accent: UIColor(palette.mint),
                        track: UIColor(palette.raised), onEditingChanged: onEditingChanged)
                .frame(minWidth: 44, minHeight: 44, maxHeight: 44)
        } else if let step {
            Slider(value: $value, in: range, step: step, onEditingChanged: onEditingChanged)
                .accessibilityLabel(Text(LocalizedStringKey(label)))
        } else {
            Slider(value: $value, in: range, onEditingChanged: onEditingChanged)
                .accessibilityLabel(Text(LocalizedStringKey(label)))
        }
    }
}

private struct NativeRuler: UIViewRepresentable {
    @Binding var value: Double
    let scale: AdjustmentRulerScale
    let label: String
    let enabled: Bool
    let haptics: Bool
    let accent: UIColor
    let track: UIColor
    let onEditingChanged: (Bool) -> Void

    func makeUIView(context: Context) -> RulerView { RulerView(frame: .zero) }
    func updateUIView(_ uiView: RulerView, context: Context) {
        let binding = $value
        uiView.configure(scale: scale, value: value, label: label, enabled: enabled,
                         haptics: haptics, accent: accent, track: track,
                         changed: { binding.wrappedValue = $0 }, editing: onEditingChanged)
    }
    static func dismantleUIView(_ uiView: RulerView, coordinator: ()) {
        uiView.finish(deferred: true)
    }
}

private final class RulerView: UIView, UIGestureRecognizerDelegate {
    private var scale: AdjustmentRulerScale?
    private var value = 0.0
    private var accent = UIColor.systemPink
    private var track = UIColor.darkGray
    private var enabled = true
    private var useHaptics = true
    private var changed: (Double) -> Void = { _ in }
    private var editing: (Bool) -> Void = { _ in }
    private var origin: Double?
    private var activeEditing: ((Bool) -> Void)?
    private var feedback: UISelectionFeedbackGenerator?
    private var lastHaptic = 0.0
    private var lastDetent: Int?
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(drag(_:)))
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isAccessibilityElement = true
        accessibilityTraits = [.adjustable]
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        tap.require(toFail: pan)
        addGestureRecognizer(pan); addGestureRecognizer(tap)
    }
    required init?(coder: NSCoder) { return nil }

    func configure(scale: AdjustmentRulerScale, value: Double, label: String, enabled: Bool,
                   haptics: Bool, accent: UIColor, track: UIColor,
                   changed: @escaping (Double) -> Void, editing: @escaping (Bool) -> Void) {
        if self.scale != scale || !enabled { finish(deferred: true) }
        self.scale = scale
        self.value = scale.value(value, magnet: false)
        self.enabled = enabled
        self.useHaptics = haptics
        if !haptics { feedback = nil }
        self.accent = accent; self.track = track
        self.changed = changed; self.editing = editing
        isUserInteractionEnabled = enabled
        accessibilityTraits = enabled ? [.adjustable] : [.adjustable, .notEnabled]
        accessibilityLabel = label
        accessibilityIdentifier = "adjustment.ruler." + label
        accessibilityValue = String(format: "%.2f", self.value)
        setNeedsDisplay()
    }

    private var travel: Double { max(1, Double(bounds.width) * 1.15) }
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard super.gestureRecognizerShouldBegin(gestureRecognizer) else { return false }
        guard enabled, scale != nil else { return false }
        if gestureRecognizer === pan {
            let movement = pan.translation(in: self)
            let velocity = pan.velocity(in: self)
            return AdjustmentRulerScale.acceptsHorizontalPan(
                translationX: Double(movement.x), translationY: Double(movement.y),
                velocityX: Double(velocity.x), velocityY: Double(velocity.y))
        }
        return true
    }

    /// Only the enclosing scroll view's pan waits for our axis decision.
    /// Once the ruler accepts a horizontal stroke, the scroll view must not
    /// start a competing pan; a vertical stroke fails our axis test and
    /// remains available to the scroll view. Never disable a scroll view or
    /// install a permanent failure dependency on a reused inspector.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === pan,
              let scroll = otherGestureRecognizer.view as? UIScrollView,
              otherGestureRecognizer === scroll.panGestureRecognizer else { return false }
        return isDescendant(of: scroll)
    }

    private func begin() {
        guard let scale, origin == nil, enabled else { return }
        origin = value
        activeEditing = editing
        activeEditing?(true)
        if useHaptics {
            feedback = UISelectionFeedbackGenerator()
            feedback?.prepare()
        }
        lastDetent = scale.detent(value)
        lastHaptic = 0
    }

    func finish(deferred: Bool = false) {
        guard origin != nil else { return }
        origin = nil; feedback = nil; lastDetent = nil
        let end = activeEditing
        activeEditing = nil
        if deferred { DispatchQueue.main.async { end?(false) } } else { end?(false) }
        setNeedsDisplay()
    }

    private func setUserValue(_ next: Double) {
        guard let scale, enabled, next != value else { return }
        value = next
        changed(next)
        accessibilityValue = String(format: "%.2f", next)
        if let feedback, useHaptics {
            let detent = scale.detent(next), now = CACurrentMediaTime()
            if detent != lastDetent {
                lastDetent = detent
                if now - lastHaptic >= 0.085 {
                    feedback.selectionChanged()
                    feedback.prepare()
                    lastHaptic = now
                }
            }
        }
        setNeedsDisplay()
    }

    @objc private func drag(_ recognizer: UIPanGestureRecognizer) {
        switch recognizer.state {
        case .began: begin(); fallthrough
        case .changed, .ended:
            if let scale, let origin {
                setUserValue(scale.dragged(from: origin, translation: Double(recognizer.translation(in: self).x),
                                           travel: travel))
            }
            if recognizer.state == .ended { finish() }
        case .cancelled, .failed: finish()
        default: break
        }
    }

    @objc private func tapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, let scale, enabled else { return }
        let distance = Double(recognizer.location(in: self).x - bounds.midX)
        guard abs(distance) >= 5 else { return }
        begin()
        setUserValue(scale.dragged(from: value, translation: -distance, travel: travel))
        finish()
    }

    override func accessibilityIncrement() { adjustAccessibility(1) }
    override func accessibilityDecrement() { adjustAccessibility(-1) }
    private func adjustAccessibility(_ direction: Int) {
        guard let scale, enabled else { return }
        begin(); setUserValue(scale.increment(value, direction: direction)); finish()
    }

    override func draw(_ rect: CGRect) {
        guard let scale, let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        let box = bounds.insetBy(dx: 1, dy: 5)
        track.withAlphaComponent(enabled ? 0.75 : 0.33).setFill()
        UIBezierPath(roundedRect: box, cornerRadius: 16).fill()
        ctx.saveGState()
        UIBezierPath(roundedRect: box, cornerRadius: 16).addClip()
        let center = bounds.midX, y = bounds.midY
        let position = scale.fraction(value)
        // 41 immutable tick candidates; only visible ticks are drawn.
        for index in 0...40 {
            let fraction = Double(index) / 40
            let x = center + CGFloat((fraction - position) * travel)
            guard x >= box.minX, x <= box.maxX else { continue }
            let major = index.isMultiple(of: 4)
            let height: CGFloat = major ? 18 : (index.isMultiple(of: 2) ? 11 : 6)
            let falloff = max(0.25, 1 - abs(x - center) / max(1, box.width) * 1.2)
            ctx.setStrokeColor(accent.withAlphaComponent((major ? 0.8 : 0.45) * falloff * (enabled ? 1 : 0.4)).cgColor)
            ctx.setLineWidth(major ? 1.5 : 1)
            ctx.move(to: CGPoint(x: x, y: y - height / 2)); ctx.addLine(to: CGPoint(x: x, y: y + height / 2))
            ctx.strokePath()
        }
        ctx.restoreGState()
        accent.withAlphaComponent(enabled ? 0.15 : 0.07).setFill()
        UIBezierPath(roundedRect: CGRect(x: center - 11, y: y - 15, width: 22, height: 30), cornerRadius: 10).fill()
        accent.withAlphaComponent(enabled ? 1 : 0.4).setFill()
        UIBezierPath(roundedRect: CGRect(x: center - 1.5, y: y - 14, width: 3, height: 28), cornerRadius: 1.5).fill()
    }
#if DEBUG
    @MainActor static func qualify() throws -> String {
        guard let scale = AdjustmentRulerScale(range: -1...1, step: 0.1, neutral: 0) else {
            throw RulerWitnessFailure()
        }
        let ruler = RulerView(frame: CGRect(x: 0, y: 0, width: 240, height: 44))
        let inspector = UIScrollView(frame: CGRect(x: 0, y: 0, width: 240, height: 100))
        let unrelated = UIScrollView()
        inspector.addSubview(ruler)
        guard ruler.gestureRecognizer(ruler.pan, shouldBeRequiredToFailBy: inspector.panGestureRecognizer),
              !ruler.gestureRecognizer(ruler.pan, shouldBeRequiredToFailBy: unrelated.panGestureRecognizer),
              !ruler.gestureRecognizer(ruler.tap, shouldBeRequiredToFailBy: inspector.panGestureRecognizer),
              AdjustmentRulerScale.acceptsHorizontalPan(translationX: -12, translationY: 1, velocityX: 0, velocityY: 0),
              !AdjustmentRulerScale.acceptsHorizontalPan(translationX: 1, translationY: 12, velocityX: 0, velocityY: 0)
        else { throw RulerWitnessFailure() }
        var events: [String] = []
        func configure(_ value: Double, enabled: Bool = true) {
            ruler.configure(scale: scale, value: value, label: "Witness", enabled: enabled,
                            haptics: false, accent: .systemPink, track: .darkGray,
                            changed: { events.append(String(format: "value %.1f", $0)) },
                            editing: { events.append($0 ? "begin" : "end") })
        }
        configure(0)
        configure(0.5)
        guard events.isEmpty else { throw RulerWitnessFailure() }
        ruler.begin()
        ruler.setUserValue(0.7)
        ruler.setUserValue(0.7)
        ruler.setUserValue(1)
        ruler.finish()
        ruler.finish()
        guard events == ["begin", "value 0.7", "value 1.0", "end"],
              ruler.feedback == nil else { throw RulerWitnessFailure() }
        events.removeAll()
        ruler.accessibilityDecrement()
        guard events == ["begin", "value 0.9", "end"] else { throw RulerWitnessFailure() }
        events.removeAll(); configure(0.9, enabled: false)
        ruler.accessibilityIncrement()
        guard events.isEmpty else { throw RulerWitnessFailure() }
        return "ADJUSTMENT_RULER_V1: native control user callbacks grouped, no duplicate step, disabled haptics and accessibility adjustment. RULER_SCROLL_ARBITRATION_V1: dynamic ancestor-pan priority; vertical and unrelated controls are not captured."
    }
#endif

}


#if DEBUG
private struct RulerWitnessFailure: LocalizedError {
    var errorDescription: String? { "Native adjustment ruler lifecycle failed." }
}
@MainActor enum AdjustmentRulerQualification {
    static func run() throws -> String { try RulerView.qualify() }
}
#endif
