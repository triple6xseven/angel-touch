// SPDX-License-Identifier: MIT

/// A short-lived relative input buffer. It never keeps the player's clock.
/// The host drains after a seek settles, using the player's actual time.
public struct TimelineJog: Sendable {
    public private(set) var steps: Int = 0
    public var hasInput: Bool { steps != 0 }

    public init() {}

    public mutating func reset() { steps = 0 }

    public mutating func enqueue(_ count: Int) {
        let (next, overflow) = steps.addingReportingOverflow(count)
        steps = overflow ? (count < 0 ? .min : .max) : next
    }

    /// Coalesce any number of steps in constant time. The first step follows
    /// the editor grid, including a partial frame at the end of the project.
    public mutating func drain(from tick: Int64, duration: Int64, pending: Bool) -> Int64? {
        guard duration > 0 else { reset(); return nil }
        guard !pending, hasInput else { return nil }
        defer { reset() }
        let current = min(duration, max(0, tick))
        let forward = steps > 0
        let first = TimelineNavigationPlan.step(from: current, forward: forward, duration: duration)
        let available = forward ? duration - first : first
        let (travel, overflow) = (UInt64(steps.magnitude) - 1)
            .multipliedReportingOverflow(by: UInt64(TimelineNavigationPlan.stepTicks))
        let extra = overflow ? available : Int64(min(UInt64(available), travel))
        let target = forward ? first + extra : first - extra
        return target == current ? nil : target
    }

    public enum Action: Equatable, Sendable {
        case step(Int)
        case zoom(Bool)
    }

    /// Incremental gesture deltas in points. Keep the chosen axis stable for
    /// an entire two-finger gesture, even if its direction drifts.
    public struct Motion: Sendable {
        public enum Source: Equatable, Sendable { case drag, discrete, continuous }
        public enum Mode: Equatable, Sendable { case normal, fast, zoom }

        private var horizontal: Bool?
        private var remainder = 0.0
        private var lastMode: Mode?
        private var lastSource: Source?

        public init() {}

        public mutating func reset() { self = Self() }

        public mutating func consume(dx: Double, dy: Double, source: Source, mode: Mode) -> Action? {
            guard dx.isFinite, dy.isFinite else { reset(); return nil }
            guard dx != 0 || dy != 0 else { return nil }
            if source != lastSource || mode != lastMode {
                reset()
                lastSource = source
                lastMode = mode
            }
            if horizontal == nil || source == .discrete {
                horizontal = source == .drag || abs(dx) >= abs(dy)
            }
            let delta = horizontal == true ? dx : -dy
            guard delta != 0 else { return nil }
            let units: Int
            if source == .discrete {
                // Wheel notches arrive with device-specific pixel amplitudes.
                units = delta > 0 ? 1 : -1
            } else {
                let spacing: Double = mode == .zoom ? 32 : (source == .drag ? 8 : 12)
                remainder += min(1_024, max(-1_024, delta))
                units = Int(remainder / spacing)
                remainder -= Double(units) * spacing
            }
            guard units != 0 else { return nil }
            if mode == .zoom { return .zoom(units > 0) }
            return .step(units * (mode == .fast ? 5 : 1))
        }
    }
}
