// SPDX-License-Identifier: MIT
import Foundation

/// User-facing rate choices. A short source segment may not represent every
/// ratio on the 600 Hz clock. Drafts preserve all source ticks and choose the
/// closest admissible output duration; callers display the actual rate.
public enum VelocityRate: Int, CaseIterable, Sendable {
    case quarter = 25, third = 33, half = 50, twoThirds = 67,
         threeQuarters = 75, normal = 100, fiveQuarters = 125,
         oneAndHalf = 150, double = 200, triple = 300, quadruple = 400

    public var units: (source: Int64, output: Int64) {
        switch self {
        case .quarter: return (1,4)
        case .third: return (1,3)
        case .half: return (1,2)
        case .twoThirds: return (2,3)
        case .threeQuarters: return (3,4)
        case .normal: return (1,1)
        case .fiveQuarters: return (5,4)
        case .oneAndHalf: return (3,2)
        case .double: return (2,1)
        case .triple: return (3,1)
        case .quadruple: return (4,1)
        }
    }

    public var multiplier: Double { Double(units.source) / Double(units.output) }

    /// Nearest output tick, ties round up. Full-width integer arithmetic
    /// keeps this exact even for a very long project; never trap or exceed bounds.
    public func piece(sourceTicks: Int64) -> VelocityPiece? {
        guard sourceTicks > 0 else { return nil }
        let ratio = units
        let divisor = UInt64(ratio.source)
        let product = UInt64(sourceTicks).multipliedFullWidth(by: UInt64(ratio.output))
        guard product.high < divisor else { return nil }
        let result = divisor.dividingFullWidth(product)
        var rounded = result.quotient
        if result.remainder >= (divisor + 1) / 2 {
            let (next, overflow) = rounded.addingReportingOverflow(1)
            guard !overflow else { return nil }
            rounded = next
        }
        // At 4× an odd source length must round upwards at the legal bound.
        let minOutput = UInt64(sourceTicks / 4 + (sourceTicks % 4 == 0 ? 0 : 1))
        guard let output = Int64(exactly: max(minOutput, rounded)),
              let value = VelocityPiece(sourceTicks: sourceTicks, timelineTicks: output),
              value.sourceUnit <= Int64(Int32.max), value.timelineUnit <= Int64(Int32.max)
        else { return nil }
        return value
    }
}

/// Nonpersistent editing buffer. Redundant adjacent equal-rate sections stay
/// visible while editing, but the committed VelocityPlan canonicalizes them.
/// Every operation is an atomic value edit and preserves the source extent.
public struct VelocityDraft: Equatable, Sendable {
    public static let minimumNewSourceTicks: Int64 = 60
    public static let minimumNewOutputTicks: Int64 = 20
    public private(set) var sections: [VelocityPiece]
    public let sourceDuration: Int64
    public private(set) var timelineDuration: Int64

    public init(plan: VelocityPlan) {
        sections = plan.pieces
        sourceDuration = plan.sourceDuration
        timelineDuration = plan.timelineDuration
    }

    public var plan: VelocityPlan {
        // All operations validate the bounded canonical plan before mutation.
        VelocityPlan(pieces: sections)!
    }

    public func sourceStart(of index: Int) -> Int64? {
        guard sections.indices.contains(index) else { return nil }
        return sections[..<index].reduce(0) { $0 + $1.sourceTicks }
    }

    public func section(atSourceOffset offset: Int64) -> Int? {
        guard offset >= 0, offset <= sourceDuration else { return nil }
        var end: Int64 = 0
        for (index, piece) in sections.enumerated() {
            end += piece.sourceTicks
            if offset < end { return index }
        }
        return sections.indices.last
    }

    private mutating func replace(with next: [VelocityPiece]) -> Bool {
        guard let candidate = VelocityPlan(pieces: next), candidate.sourceDuration == sourceDuration
        else { return false }
        sections = next
        timelineDuration = candidate.timelineDuration
        return true
    }

    @discardableResult public mutating func setRate(_ rate: VelocityRate, at index: Int) -> Bool {
        guard sections.indices.contains(index),
              let piece = rate.piece(sourceTicks: sections[index].sourceTicks) else { return false }
        var next = sections; next[index] = piece
        return replace(with: next)
    }

    /// Return the actual legal cut, nearest to a user's source-clock marker.
    /// Both sides retain the old rational rate. Ties choose the earlier cut.
    public func snappedSplit(atSourceOffset offset: Int64) -> Int64? {
        guard let index = section(atSourceOffset: offset), let start = sourceStart(of: index),
              sections.count < VelocityPlan.maximumPieces else { return nil }
        let p = sections[index], u = p.sourceUnit, v = p.timelineUnit
        let multiple = p.sourceTicks / u
        func ceilDiv(_ a: Int64, _ b: Int64) -> Int64 { a / b + (a % b == 0 ? 0 : 1) }
        let lower = max(ceilDiv(Self.minimumNewSourceTicks,u),ceilDiv(Self.minimumNewOutputTicks,v))
        let upper = multiple - lower
        guard lower <= upper, lower > 0 else { return nil }
        let local = offset - start
        let q = local / u, r = local % u
        let nearest = q + (r > u - r ? 1 : 0)
        return start + min(upper,max(lower,nearest)) * u
    }

    /// Add a visible key boundary without modifying playback until its rate
    /// is changed. Return the snapped source position for a truthful UI.
    @discardableResult public mutating func split(atSourceOffset offset: Int64) -> Int64? {
        guard let cut = snappedSplit(atSourceOffset: offset), let index = section(atSourceOffset: cut),
              let start = sourceStart(of: index) else { return nil }
        let p = sections[index], s = cut - start
        guard let t = p.timelineOffset(forExactSourceOffset: s),
              let left = VelocityPiece(sourceTicks: s,timelineTicks:t),
              let right = VelocityPiece(sourceTicks:p.sourceTicks-s,timelineTicks:p.timelineTicks-t) else { return nil }
        var next = sections; next.replaceSubrange(index...index,with:[left,right])
        return replace(with:next) ? cut : nil
    }

    /// Smooth the outgoing join while retaining total duration and every
    /// original source tick. Failure leaves the existing draft untouched.
    @discardableResult public mutating func smoothWithNext(at index: Int, maximumWindow: Int64) -> VelocitySmoothing? {
        guard sections.indices.contains(index), index < sections.count-1,
              let transition = VelocitySmoothing.join(sections[index], sections[index+1],
                                                     maximumWindow: maximumWindow),
              sections.count - 2 + transition.pieces.count <= VelocityPlan.maximumPieces
        else { return nil }
        var next = sections
        next.replaceSubrange(index...(index+1), with: transition.pieces)
        let before = timelineDuration
        guard let candidate = VelocityPlan(pieces: next), candidate.timelineDuration == before,
              replace(with: next) else { return nil }
        return transition
    }

    /// Remove one boundary. The combined section keeps the total elapsed time
    /// and all source ticks; its rate is the exact weighted mean of both parts.
    @discardableResult public mutating func mergeWithNext(at index: Int) -> Bool {
        guard sections.indices.contains(index), index < sections.count - 1 else { return false }
        let a = sections[index], b = sections[index+1]
        guard let joined = VelocityPiece(sourceTicks:a.sourceTicks+b.sourceTicks,
                                         timelineTicks:a.timelineTicks+b.timelineTicks),
              joined.sourceUnit <= Int64(Int32.max), joined.timelineUnit <= Int64(Int32.max)
        else { return false }
        var next = sections; next.replaceSubrange(index...(index+1),with:[joined])
        return replace(with:next)
    }
}
