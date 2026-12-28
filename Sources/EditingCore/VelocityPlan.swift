// SPDX-License-Identifier: MIT
import Foundation

/// A forward, exact rational segment on the shared 600 Hz edit clock.
/// Rate is sourceTicks / timelineTicks. No floating-point rate is persisted.
public struct VelocityPiece: Equatable, Codable, Sendable {
    public let sourceTicks: Int64
    public let timelineTicks: Int64

    public init?(sourceTicks: Int64, timelineTicks: Int64) {
        guard sourceTicks > 0, timelineTicks > 0,
              Self.atMostFour(sourceTicks, timelineTicks),
              Self.atMostFour(timelineTicks, sourceTicks) else { return nil }
        self.sourceTicks = sourceTicks
        self.timelineTicks = timelineTicks
    }

    /// Avoid overflow in 4 * denominator at enormous valid source origins.
    private static func atMostFour(_ numerator: Int64, _ denominator: Int64) -> Bool {
        let q = numerator / denominator
        return q < 4 || (q == 4 && numerator % denominator == 0)
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a, y = b
        while y != 0 { let r = x % y; x = y; y = r }
        return x
    }

    public var sourceUnit: Int64 { sourceTicks / Self.gcd(sourceTicks, timelineTicks) }
    public var timelineUnit: Int64 { timelineTicks / Self.gcd(sourceTicks, timelineTicks) }

    /// Exact edit boundaries are stricter than sample lookup. A fractional
    /// source/timeline boundary is rejected, never snapped by this core.
    public func timelineOffset(forExactSourceOffset offset: Int64) -> Int64? {
        let divisor = Self.gcd(sourceTicks, timelineTicks)
        let a = sourceTicks / divisor, b = timelineTicks / divisor
        guard offset >= 0, offset <= sourceTicks, offset.isMultiple(of: a) else { return nil }
        return (offset / a) * b
    }

    public func sourceOffset(forExactTimelineOffset offset: Int64) -> Int64? {
        let divisor = Self.gcd(sourceTicks, timelineTicks)
        let a = sourceTicks / divisor, b = timelineTicks / divisor
        guard offset >= 0, offset <= timelineTicks, offset.isMultiple(of: b) else { return nil }
        return (offset / b) * a
    }

    private enum CodingKeys: String, CodingKey { case sourceTicks, timelineTicks }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let source = try c.decode(Int64.self, forKey: .sourceTicks)
        let timeline = try c.decode(Int64.self, forKey: .timelineTicks)
        guard let value = Self(sourceTicks: source, timelineTicks: timeline) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Expected positive durations with a rate in 0.25×…4×."))
        }
        self = value
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sourceTicks, forKey: .sourceTicks)
        try c.encode(timelineTicks, forKey: .timelineTicks)
    }
}

/// A bounded, canonical rate plan. Uses ClipTimeMap for sampling and captions;
/// individual rational spans are the native composition inputs. Projects
/// persist a variable plan in schema v8 and reject incompatible readers.
public struct VelocityPlan: Equatable, Codable, Sendable {
    public static let maximumPieces = ClipTimeMap.maximumKnots - 1
    public let pieces: [VelocityPiece]
    public let sourceDuration: Int64
    public let timelineDuration: Int64

    public init?(pieces input: [VelocityPiece]) {
        guard !input.isEmpty, input.count <= Self.maximumPieces else { return nil }
        var canonical: [VelocityPiece] = []
        canonical.reserveCapacity(input.count)
        var source: Int64 = 0, timeline: Int64 = 0
        for piece in input {
            let (s, so) = source.addingReportingOverflow(piece.sourceTicks)
            let (t, to) = timeline.addingReportingOverflow(piece.timelineTicks)
            guard !so, !to else { return nil }
            source = s; timeline = t
            if let last = canonical.last, last.sourceUnit == piece.sourceUnit,
               last.timelineUnit == piece.timelineUnit {
                // Both sums are bounded by the validated global totals.
                guard let combined = VelocityPiece(sourceTicks: last.sourceTicks + piece.sourceTicks,
                      timelineTicks: last.timelineTicks + piece.timelineTicks) else { return nil }
                canonical[canonical.count - 1] = combined
            } else { canonical.append(piece) }
        }
        self.pieces = canonical
        sourceDuration = source
        timelineDuration = timeline
    }

    public var isUnitSpeed: Bool {
        pieces.count == 1 && sourceDuration == timelineDuration
    }

    public static func constant(sourceTicks: Int64, speed: PlaybackSpeed?) -> Self? {
        let timeline: Int64
        if let speed {
            guard let duration = speed.duration(forSourceTicks: sourceTicks) else { return nil }
            timeline = duration
        } else { timeline = sourceTicks }
        guard let piece = VelocityPiece(sourceTicks: sourceTicks, timelineTicks: timeline) else { return nil }
        return Self(pieces: [piece])
    }

    public func timeMap(sourceStart: Int64, timelineStart: Int64) -> ClipTimeMap? {
        // Preserve the cheap existing constant-rate representation.
        if pieces.count == 1 {
            return ClipTimeMap(sourceStart: sourceStart, sourceDuration: sourceDuration,
                               timelineStart: timelineStart, timelineDuration: timelineDuration)
        }
        var knots = [ClipTimeMap.Knot(timelineOffset: 0, sourceOffset: 0)]
        knots.reserveCapacity(pieces.count + 1)
        var s: Int64 = 0, t: Int64 = 0
        for piece in pieces {
            s += piece.sourceTicks; t += piece.timelineTicks
            knots.append(.init(timelineOffset: t, sourceOffset: s))
        }
        return ClipTimeMap(sourceStart: sourceStart, sourceDuration: sourceDuration,
                           timelineStart: timelineStart, timelineDuration: timelineDuration, knots: knots)
    }

    /// Exact split on the timeline clock, leaving two nonempty plans. The
    /// same rational slopes are preserved, so repeated edits cannot drift.
    public func split(atTimelineOffset offset: Int64) -> (left: Self, right: Self)? {
        guard offset > 0, offset < timelineDuration else { return nil }
        var consumed: Int64 = 0
        for (index, piece) in pieces.enumerated() {
            let end = consumed + piece.timelineTicks
            if offset == end {
                guard let a = Self(pieces: Array(pieces[...index])),
                      let b = Self(pieces: Array(pieces[(index + 1)...])) else { return nil }
                return (a, b)
            }
            if offset < end {
                let t = offset - consumed
                guard let s = piece.sourceOffset(forExactTimelineOffset: t),
                      let aPiece = VelocityPiece(sourceTicks: s, timelineTicks: t),
                      let bPiece = VelocityPiece(sourceTicks: piece.sourceTicks - s,
                                                 timelineTicks: piece.timelineTicks - t),
                      let a = Self(pieces: Array(pieces[..<index]) + [aPiece]),
                      let b = Self(pieces: [bPiece] + Array(pieces[(index + 1)...]))
                else { return nil }
                return (a, b)
            }
            consumed = end
        }
        return nil
    }

    public func split(atSourceOffset offset: Int64) -> (left: Self, right: Self)? {
        guard offset > 0, offset < sourceDuration else { return nil }
        var s: Int64 = 0, t: Int64 = 0
        for piece in pieces {
            let end = s + piece.sourceTicks
            if offset <= end {
                guard let local = piece.timelineOffset(forExactSourceOffset: offset - s) else { return nil }
                return split(atTimelineOffset: t + local)
            }
            s = end; t += piece.timelineTicks
        }
        return nil
    }

    public struct Span: Equatable, Sendable {
        public let sourceStart: Int64
        public let sourceDuration: Int64
        public let timelineStart: Int64
        public let timelineDuration: Int64
    }

    /// Source-track intersections (e.g. embedded audio starts late). The
    /// result preserves absolute project placement, including gaps outside the
    /// supplied track. A fractional native boundary is explicitly unsupported.
    /// No overlap is an empty array, invalid geometry is nil.
    public func nativeSpans(sourceStart: Int64, timelineStart: Int64,
                            intersecting sourceRange: Range<Int64>? = nil) -> [Span]? {
        guard let map = timeMap(sourceStart: sourceStart, timelineStart: timelineStart) else { return nil }
        let range = sourceRange ?? (map.sourceStart..<map.sourceEnd)
        let lower = max(map.sourceStart, range.lowerBound)
        let upper = min(map.sourceEnd, range.upperBound)
        guard lower < upper else { return [] }
        var s = sourceStart, t = timelineStart
        var output: [Span] = []
        output.reserveCapacity(pieces.count)
        for piece in pieces {
            let end = s + piece.sourceTicks
            let a = max(lower, s), b = min(upper, end)
            if a < b {
                guard let ta = piece.timelineOffset(forExactSourceOffset: a - s),
                      let tb = piece.timelineOffset(forExactSourceOffset: b - s), tb > ta else { return nil }
                output.append(.init(sourceStart: a, sourceDuration: b - a,
                                    timelineStart: t + ta, timelineDuration: tb - ta))
            }
            s = end; t += piece.timelineTicks
            if s >= upper { break }
        }
        return output
    }

    /// Trim by exact source boundaries, re-anchored at zero. Nothing rounds
    /// or silently changes slope, and an entirely outside range is invalid.
    public func slice(sourceOffsets range: Range<Int64>) -> Self? {
        guard range.lowerBound >= 0, range.upperBound <= sourceDuration,
              let spans = nativeSpans(sourceStart: 0, timelineStart: 0, intersecting: range)
        else { return nil }
        let result = spans.compactMap {
            VelocityPiece(sourceTicks: $0.sourceDuration, timelineTicks: $0.timelineDuration)
        }
        guard result.count == spans.count else { return nil }
        return Self(pieces: result)
    }

    /// Strict bounded decode for a versioned project schema. No unbounded array
    /// allocation or bypass of the rate/overflow checks.
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var values: [VelocityPiece] = []
        if let count = c.count {
            guard (1...Self.maximumPieces).contains(count) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "Unsupported velocity segment count."))
            }
            values.reserveCapacity(count)
        }
        while !c.isAtEnd {
            guard values.count < Self.maximumPieces else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                    debugDescription: "Too many velocity segments."))
            }
            values.append(try c.decode(VelocityPiece.self))
        }
        guard let valid = Self(pieces: values) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Invalid velocity duration or rate."))
        }
        self = valid
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        for piece in pieces { try c.encode(piece) }
    }
}

/// Bounded, stepped velocity presets. Intermediate rational rates approximate
/// a ramp while maintaining exact trim/split boundaries. They are not optical
/// flow, motion interpolation, or a continuous acceleration claim.
public enum VelocityPreset: String, CaseIterable, Sendable {
    case pulse, accelerate, slowFinish

    public var label: String {
        switch self {
        case .pulse: return "Velocity pulse"
        case .accelerate: return "Accelerate"
        case .slowFinish: return "Slow finish"
        }
    }

    /// (source units, timeline units); all within 0.25×…4×.
    private var rates: [(Int64, Int64)] {
        switch self {
        case .pulse:
            return [(1,1),(3,2),(2,1),(3,2),(1,1),(3,4),(1,2),(3,4),(1,1)]
        case .accelerate:
            return [(1,2),(2,3),(1,1),(3,2),(2,1),(3,1),(4,1)]
        case .slowFinish:
            return [(2,1),(3,2),(1,1),(3,4),(1,2),(1,3),(1,4)]
        }
    }

    public func plan(sourceDuration: Int64) -> VelocityPlan? {
        let rates = rates
        guard sourceDuration > 0 else { return nil }
        let nominal = sourceDuration / Int64(rates.count)
        // Each source and output step must be long enough to make this a
        // meaningful edit instead of a sub-frame rate transition.
        var extents: [Int64] = []
        var consumed: Int64 = 0
        for (s, _) in rates {
            let duration = nominal - nominal % s
            guard duration >= 60 else { return nil }
            extents.append(duration)
            consumed += duration
        }
        // Assign leftover source ticks to an exact 1-source-unit rate rather
        // than discarding frames or rounding other segments independently.
        guard let remainderIndex = rates.firstIndex(where: { $0.0 == 1 && $0.1 == 1 }) else { return nil }
        extents[remainderIndex] += sourceDuration - consumed
        var pieces: [VelocityPiece] = []
        for ((s, t), duration) in zip(rates, extents) {
            let (output, overflow) = (duration / s).multipliedReportingOverflow(by: t)
            guard !overflow, output >= 20, let piece = VelocityPiece(sourceTicks: duration, timelineTicks: output)
            else { return nil }
            pieces.append(piece)
        }
        return VelocityPlan(pieces: pieces)
    }
}
