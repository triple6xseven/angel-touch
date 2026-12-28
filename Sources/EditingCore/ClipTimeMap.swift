// SPDX-License-Identifier: MIT
import Foundation

/// A bounded monotone, piecewise-linear map between two distinct clocks.
/// All integer projections floor at shared boundaries using full-width
/// products. Adjacent ranges therefore cannot gain a tick from independent
/// rounding. A boundary is not a sample: the final boundary is valid but
/// the final timeline tick is excluded from playback.
public struct ClipTimeMap: Equatable, Sendable {
    public struct Knot: Equatable, Sendable {
        public let timelineOffset: Int64
        public let sourceOffset: Int64
        public init(timelineOffset: Int64, sourceOffset: Int64) {
            self.timelineOffset = timelineOffset
            self.sourceOffset = sourceOffset
        }
    }

    public static let maximumKnots = 257
    public let sourceStart: Int64
    public let sourceEnd: Int64
    public let timelineStart: Int64
    public let timelineEnd: Int64
    public let reversed: Bool
    // Nil is the ordinary single linear interval: no array allocation on
    // the existing unit-speed path. Knots are derived from persisted rates.
    private let knots: [Knot]?

    public var sourceDuration: Int64 { sourceEnd - sourceStart }
    public var timelineDuration: Int64 { timelineEnd - timelineStart }
    public var isUnitSpeed: Bool {
        sourceDuration == timelineDuration &&
            (knots?.allSatisfy { $0.timelineOffset == $0.sourceOffset } ?? true)
    }

    public init?(sourceStart: Int64, sourceDuration: Int64,
                 timelineStart: Int64, timelineDuration: Int64,
                 reversed: Bool = false, knots: [Knot]? = nil) {
        guard sourceStart >= 0, timelineStart >= 0,
              sourceDuration > 0, timelineDuration > 0 else { return nil }
        let (sourceEnd, sourceOverflow) = sourceStart.addingReportingOverflow(sourceDuration)
        let (timelineEnd, timelineOverflow) = timelineStart.addingReportingOverflow(timelineDuration)
        guard !sourceOverflow, !timelineOverflow else { return nil }
        if let knots {
            guard (2...Self.maximumKnots).contains(knots.count),
                  knots.first == Knot(timelineOffset: 0, sourceOffset: 0),
                  knots.last == Knot(timelineOffset: timelineDuration, sourceOffset: sourceDuration)
            else { return nil }
            for (a, b) in zip(knots, knots.dropFirst()) {
                guard a.timelineOffset < b.timelineOffset, a.sourceOffset < b.sourceOffset else { return nil }
            }
        }
        self.sourceStart = sourceStart
        self.sourceEnd = sourceEnd
        self.timelineStart = timelineStart
        self.timelineEnd = timelineEnd
        self.reversed = reversed
        self.knots = knots
    }

    /// The inclusive edit boundary, in source coordinates.
    public func sourceBoundary(atTimelineTick tick: Int64) -> Int64? {
        guard tick >= timelineStart, tick <= timelineEnd else { return nil }
        let offset = project(tick - timelineStart, fromTimeline: true)
        return reversed ? sourceEnd - offset : sourceStart + offset
    }

    /// The half-open sample tick. Reverse starts at sourceEnd - 1, not sourceEnd.
    public func sourceSample(atTimelineTick tick: Int64) -> Int64? {
        guard tick >= timelineStart, tick < timelineEnd,
              let boundary = sourceBoundary(atTimelineTick: tick) else { return nil }
        return reversed ? boundary - 1 : boundary
    }

    public func timelineBoundary(atSourceTick tick: Int64) -> Int64? {
        guard tick >= sourceStart, tick <= sourceEnd else { return nil }
        let offset = reversed ? sourceEnd - tick : tick - sourceStart
        return timelineStart + project(offset, fromTimeline: false)
    }

    /// Project a source interval, intersecting the clip, in playback order.
    /// A fast interval may round to zero timeline ticks and must not invent
    /// a visible sample or subtitle. Both adjacent intervals share a boundary.
    public func timelineRange(forSourceRange range: Range<Int64>) -> Range<Int64>? {
        let start = max(sourceStart, range.lowerBound), end = min(sourceEnd, range.upperBound)
        guard start < end,
              let a = timelineBoundary(atSourceTick: start),
              let b = timelineBoundary(atSourceTick: end), a != b else { return nil }
        return min(a, b)..<max(a, b)
    }

    /// Map a timeline interval back to an ascending source range. A split
    /// that would leave an empty source interval is explicitly rejected.
    public func sourceRange(forTimelineRange range: Range<Int64>) -> Range<Int64>? {
        guard range.lowerBound >= timelineStart, range.upperBound <= timelineEnd,
              let a = sourceBoundary(atTimelineTick: range.lowerBound),
              let b = sourceBoundary(atTimelineTick: range.upperBound), a != b else { return nil }
        return min(a, b)..<max(a, b)
    }

    /// Fractional source position for continuous effects only, not edits or
    /// integer timeline boundaries. Accept relative time to avoid subtracting
    /// large floating-point origins. The inclusive end is a curve boundary.
    public func sourcePosition(elapsedTimelineTicks elapsed: Double) -> Double? {
        guard let offset = sourceOffset(elapsedTimelineTicks: elapsed) else { return nil }
        return reversed ? Double(sourceEnd) - offset : Double(sourceStart) + offset
    }

    /// Distance travelled from the playback-leading source boundary, without
    /// converting a potentially huge absolute source origin to Double.
    public func sourceOffset(elapsedTimelineTicks elapsed: Double) -> Double? {
        guard elapsed.isFinite, elapsed >= 0, elapsed <= Double(timelineDuration) else { return nil }
        let offset: Double
        if let knots {
            var lo = 0, hi = knots.count - 1
            while hi - lo > 1 {
                let mid = lo + (hi - lo) / 2
                if Double(knots[mid].timelineOffset) <= elapsed { lo = mid } else { hi = mid }
            }
            let a = knots[lo], b = knots[hi]
            let fraction = (elapsed - Double(a.timelineOffset)) /
                Double(b.timelineOffset - a.timelineOffset)
            offset = Double(a.sourceOffset) + min(1, max(0, fraction)) * Double(b.sourceOffset - a.sourceOffset)
        } else if sourceDuration == timelineDuration { offset = elapsed }
        else { offset = (elapsed / Double(timelineDuration)) * Double(sourceDuration) }
        return offset
    }

    private func project(_ offset: Int64, fromTimeline: Bool) -> Int64 {
        let input = fromTimeline ? timelineDuration : sourceDuration
        let output = fromTimeline ? sourceDuration : timelineDuration
        if offset == input { return output }
        guard let knots else { return Self.scale(offset, by: output, over: input) }
        func x(_ k: Knot) -> Int64 { fromTimeline ? k.timelineOffset : k.sourceOffset }
        func y(_ k: Knot) -> Int64 { fromTimeline ? k.sourceOffset : k.timelineOffset }
        var lo = 0, hi = knots.count - 1
        while hi - lo > 1 {
            let mid = lo + (hi - lo) / 2
            if x(knots[mid]) <= offset { lo = mid } else { hi = mid }
        }
        let a = knots[lo], b = knots[hi]
        return y(a) + Self.scale(offset - x(a), by: y(b) - y(a), over: x(b) - x(a))
    }

    private static func scale(_ value: Int64, by output: Int64, over input: Int64) -> Int64 {
        if input == output { return value }
        // All operands are nonnegative; value <= input guarantees quotient
        // <= output <= Int64.max, even when the intermediate product is 126 bits.
        let product = UInt64(value).multipliedFullWidth(by: UInt64(output))
        return Int64(UInt64(input).dividingFullWidth(product).quotient)
    }
}

public extension Clip {
    /// Invalid persisted rate/range combinations fail project validation.
    var timelineDurationTicks: Int64 {
        if let velocityPlan { return velocityPlan.sourceDuration == sourceDurationTicks ? velocityPlan.timelineDuration : 0 }
        guard let playbackSpeed else { return sourceDurationTicks }
        return playbackSpeed.duration(forSourceTicks: sourceDurationTicks) ?? 0
    }
    var timeMap: ClipTimeMap? {
        if let velocityPlan {
            guard velocityPlan.sourceDuration == sourceDurationTicks, !reversed, playbackSpeed == nil else { return nil }
            return velocityPlan.timeMap(sourceStart: sourceStartTicks, timelineStart: timelineStartTicks)
        }
        return ClipTimeMap(sourceStart: sourceStartTicks, sourceDuration: sourceDurationTicks,
                    timelineStart: timelineStartTicks, timelineDuration: timelineDurationTicks,
                    reversed: reversed)
    }
}
