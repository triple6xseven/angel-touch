// SPDX-License-Identifier: MIT
import Foundation

/// Pure, linear mapping of project timeline ticks into scrollable content
/// points. A real time gap occupies the same width as an equally long clip.
/// It has no editing, scrolling, or playback side effects.
public struct TimelineViewport: Equatable, Sendable {
    public static let maximumContentWidth: Double = 160_000
    public static let maximumRulerMarks = 128

    public let durationTicks: Int64
    public let viewportWidth: Double
    public let contentWidth: Double

    /// A zero-length timeline is representable (the empty project). Zoom 1
    /// fits the visible width; larger finite zoom is capped in content points.
    /// A viewport wider than the content cap cannot satisfy the fit contract.
    public init?(durationTicks: Int64, viewportWidth: Double, zoom: Double) {
        guard durationTicks >= 0, viewportWidth.isFinite, viewportWidth > 0,
              viewportWidth <= Self.maximumContentWidth, zoom.isFinite, zoom >= 1 else { return nil }
        self.durationTicks = durationTicks
        self.viewportWidth = viewportWidth
        // Cap before multiplying, rather than producing infinite geometry
        // for an arbitrarily large but otherwise finite zoom.
        if zoom >= Self.maximumContentWidth / viewportWidth {
            self.contentWidth = Self.maximumContentWidth
        } else {
            self.contentWidth = min(Self.maximumContentWidth, max(viewportWidth, viewportWidth * zoom))
        }
    }

    /// Clamped to [0, contentWidth]. The two endpoints are exact. At extremely
    /// large durations multiple adjacent ticks may map to the same Double point.
    public func x(forTick tick: Int64) -> Double {
        guard durationTicks > 0, tick > 0 else { return 0 }
        if tick >= durationTicks { return contentWidth }
        return min(contentWidth, (Double(tick) / Double(durationTicks)) * contentWidth)
    }

    /// Nearest representable timeline tick, clamped to [0, durationTicks].
    /// NaN maps to the start; infinite coordinates clip to their corresponding
    /// edges. Checked conversion avoids the Int64.max-to-Double rounding trap.
    public func tick(atX x: Double) -> Int64 {
        guard durationTicks > 0, !x.isNaN, x > 0 else { return 0 }
        if x >= contentWidth { return durationTicks }
        let rounded = ((x / contentWidth) * Double(durationTicks)).rounded(.toNearestOrAwayFromZero)
        // The calculation is nonnegative, finite and no greater than the
        // Double representation of durationTicks. The latter can be 2^63,
        // beyond Int64.max, so use a failable conversion and exact final clamp.
        guard let tick = Int64(exactly: rounded) else { return durationTicks }
        return min(durationTicks, max(0, tick))
    }

    /// Absolute, zero-aligned nice tick marks inside the requested visible
    /// content range. Adaptive spacing is roughly >=72 points unless the
    /// whole timeline is smaller; at most 128 marks are emitted. Panning at
    /// fixed zoom and visible width keeps the same absolute mark grid.
    public func rulerMarks(visibleStartX: Double, visibleWidth: Double) -> [Int64] {
        guard visibleStartX.isFinite, visibleWidth.isFinite, visibleWidth > 0 else { return [] }
        let left = max(0, visibleStartX)
        // A sum of valid finite arguments may overflow to +infinity; the
        // min with the finite content edge still gives the clipped interval.
        let right = min(contentWidth, visibleStartX + visibleWidth)
        guard left <= right, left <= contentWidth, right >= 0 else { return [] }
        if durationTicks == 0 { return left == 0 ? [0] : [] }

        let span = min(contentWidth, visibleWidth)
        let spacing = max(72, span / Double(Self.maximumRulerMarks - 1))
        let ratio = min(1, spacing / contentWidth)
        let requested = (Double(durationTicks) * ratio).rounded(.up)
        let minimum = min(durationTicks, max(1, Int64(exactly: requested) ?? durationTicks))
        let step = Self.niceStep(atLeast: minimum)

        // Start at the aligned tick at/below the approximate left edge.
        // Multiplication cannot exceed the nonnegative dividend; each next
        // tick is checked before addition. Test actual x positions so rounding
        // the left/right time to a tick never exposes an out-of-view mark.
        let anchor = tick(atX: left)
        var tick = (anchor / step) * step
        var result: [Int64] = []
        result.reserveCapacity(Self.maximumRulerMarks)
        // Allow one extra iteration for an initial aligned but clipped mark,
        // while bounding the work independently of duration/visible range.
        for _ in 0...Self.maximumRulerMarks {
            let position = x(forTick: tick)
            if position > right { break }
            if position >= left {
                result.append(tick)
                if result.count == Self.maximumRulerMarks { break }
            }
            let (next, overflow) = tick.addingReportingOverflow(step)
            guard !overflow, next <= durationTicks else { break }
            tick = next
        }
        return result
    }

    /// Native 600 Hz project ticks permit human-readable subsecond/second
    /// spacing. Beyond a minute, use a 1/2/5 sequence of minute multiples.
    private static func niceStep(atLeast minimum: Int64) -> Int64 {
        let short: [Int64] = [1, 2, 3, 6, 12, 30, 60, 120, 300, 600,
                             1_200, 3_000, 6_000, 9_000, 18_000, 36_000]
        if let step = short.first(where: { $0 >= minimum }) { return step }
        var minuteUnit: Int64 = 36_000
        while true {
            for factor: Int64 in [1, 2, 5] {
                let (candidate, overflow) = minuteUnit.multipliedReportingOverflow(by: factor)
                if overflow { return Int64.max }
                if candidate >= minimum { return candidate }
            }
            let (next, overflow) = minuteUnit.multipliedReportingOverflow(by: 10)
            guard !overflow else { return Int64.max }
            minuteUnit = next
        }
    }
}
