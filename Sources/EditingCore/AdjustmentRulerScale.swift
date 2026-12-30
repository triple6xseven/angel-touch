// SPDX-License-Identifier: MIT
import Foundation

/// Independent opt-in. Existing installations have no such key and keep
/// the legacy native controls until explicitly choosing precision rulers.
public enum AdjustmentRulerPreference {
    public static let storageKey = "angel.adjustment.precisionRuler.v1"
    public static let defaultEnabled = false
}

/// Shared, input-only ruler geometry. UI chrome never changes a saved range.
public struct AdjustmentRulerScale: Equatable, Sendable {
    public let range: ClosedRange<Double>
    public let step: Double?
    public let neutral: Double?
    public init?(range: ClosedRange<Double>, step: Double? = nil, neutral: Double? = nil) {
        let span = range.upperBound - range.lowerBound
        guard span.isFinite, span > 0,
              step.map({ $0.isFinite && $0 > 0 && $0 <= span }) ?? true,
              neutral.map({ $0.isFinite && range.contains($0) }) ?? true else { return nil }
        self.range = range; self.step = step; self.neutral = neutral
    }
    public var span: Double { range.upperBound - range.lowerBound }
    public func fraction(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(0, min(1, (value - range.lowerBound) / span))
    }
    public func value(_ raw: Double, magnet: Bool = true) -> Double {
        guard raw.isFinite else { return neutral ?? range.lowerBound }
        let clamped = max(range.lowerBound, min(range.upperBound, raw))
        if clamped == range.lowerBound || clamped == range.upperBound { return clamped }
        if magnet, let neutral, abs(clamped - neutral) <= min(span * 0.012, (step ?? span) * 0.5) {
            return neutral
        }
        guard let step else { return clamped }
        return max(range.lowerBound, min(range.upperBound,
                   range.lowerBound + ((clamped - range.lowerBound) / step).rounded() * step))
    }
    /// At recognition time a slow or interrupted pan may have zero
    /// instantaneous velocity. Accumulated movement is the reliable axis
    /// witness; velocity is a fallback only before translation is measurable.
    public static func acceptsHorizontalPan(translationX: Double, translationY: Double,
                                            velocityX: Double, velocityY: Double) -> Bool {
        guard translationX.isFinite, translationY.isFinite else { return false }
        let x = abs(translationX), y = abs(translationY)
        if max(x, y) >= 2 { return x > y * 1.15 }
        guard velocityX.isFinite, velocityY.isFinite else { return false }
        return abs(velocityX) > abs(velocityY) * 1.15
    }

    /// Drag the strip left to increase. A full travel covers the range
    /// regardless of visual tick count or device orientation.
    public func dragged(from start: Double, translation: Double, travel: Double) -> Double {
        guard start.isFinite, translation.isFinite, travel.isFinite, travel > 0 else {
            return value(start, magnet: false)
        }
        guard translation != 0 else { return value(start, magnet: false) }
        return value(start - translation / travel * span)
    }
    public func increment(_ start: Double, direction: Int) -> Double {
        guard direction != 0 else { return value(start, magnet: false) }
        return value(start + Double(direction > 0 ? 1 : -1) * (step ?? span / 20), magnet: false)
    }
    /// Only ten major detents are eligible for feedback, regardless of
    /// the potentially much finer saved value step.
    public func detent(_ value: Double) -> Int { Int((fraction(value) * 10).rounded()) }
}
