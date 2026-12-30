import Foundation

/// A one-edge edit on an immutable admission snapshot. The other edge, all
/// adjacent clips, all other tracks and every original media file stay fixed.
public enum DirectTrimEdge: String, Sendable, CaseIterable {
    case leading, trailing
}

public struct DirectTrimPlan: Equatable, Sendable {
    public let clip: Clip
    public let edge: DirectTrimEdge
    public let origin: Int64
    public let bounds: ClosedRange<Int64>
    public let magnets: [Int64]

    /// The first direct-trim contract covers clips with a unit-rate source
    /// clock (including reverse). Retimed clips use their existing explicit
    /// editor until boundary extension has a defined time-map contract.
    public init?(project: Project, clipID: UUID, edge: DirectTrimEdge) {
        guard (try? project.validate()) != nil,
              let clip = project.clips.first(where: { $0.id == clipID }),
              let asset = project.assets.first(where: { $0.id == clip.assetID }),
              clip.playbackSpeed == nil, clip.velocityPlan == nil else { return nil }
        let start = clip.timelineStartTicks, end = start + clip.timelineDurationTicks
        let sourceEnd = clip.sourceStartTicks + clip.sourceDurationTicks
        var sourceLower: Int64 = 0, sourceUpper = asset.durationTicks
        // Never silently remove, stretch or extrapolate an anchored effect.
        if let motion = clip.motion {
            sourceLower = max(sourceLower, motion.sourceStartTicks)
            sourceUpper = min(sourceUpper, motion.sourceEndTicks)
        }
        if let envelope = clip.audioEnvelope {
            sourceLower = max(sourceLower, envelope.sourceStartTicks)
            sourceUpper = min(sourceUpper, envelope.sourceEndTicks)
        }
        if let mask = clip.privacyMask, let first = mask.samples.first, let last = mask.samples.last {
            sourceLower = max(sourceLower, first.tick)
            sourceUpper = min(sourceUpper, last.tick)
        }
        if let matte = clip.subjectMatte {
            sourceLower = max(sourceLower, matte.sourceStartTicks)
            sourceUpper = min(sourceUpper, matte.sourceStartTicks + matte.sourceDurationTicks)
        }
        let availableBefore = clip.reversed ? sourceUpper - sourceEnd : clip.sourceStartTicks - sourceLower
        let availableAfter = clip.reversed ? clip.sourceStartTicks - sourceLower : sourceUpper - sourceEnd
        let others = project.clips.filter { $0.id != clipID }
        let prior = others.filter { $0.track == clip.track && $0.timelineStartTicks < start }
            .map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        let next = others.filter { $0.track == clip.track && $0.timelineStartTicks >= end }
            .map(\.timelineStartTicks).min() ?? Int64.max
        let allowed: ClosedRange<Int64>
        switch edge {
        case .leading:
            allowed = max(prior, start - min(start, availableBefore))...(end - 1)
        case .trailing:
            allowed = (start + 1)...min(next, end + min(availableAfter, Int64.max - end))
        }
        self.clip = clip; self.edge = edge
        origin = edge == .leading ? start : end
        bounds = allowed
        magnets = Array(Set(others.flatMap { [$0.timelineStartTicks, $0.timelineStartTicks + $0.timelineDurationTicks] }
            .filter { allowed.contains($0) } + [origin, allowed.lowerBound, allowed.upperBound])).sorted()
    }

    /// Nearest legal edge, with deterministic tie breaking and a wider
    /// release zone to prevent magnet flicker. Distances are in display
    /// points, so zoom changes the temporal capture radius, not feel.
    public func resolve(proposed: Int64, pointsPerTick: Double, held: Int64? = nil,
                        magnet: Bool = true) -> (tick: Int64, snapped: Int64?) {
        let clamped = min(bounds.upperBound, max(bounds.lowerBound, proposed))
        guard magnet, pointsPerTick.isFinite, pointsPerTick > 0 else { return (clamped, nil) }
        func distance(_ tick: Int64) -> Double { Double(tick >= clamped ? tick - clamped : clamped - tick) * pointsPerTick }
        if let held, magnets.contains(held), distance(held) <= 12 { return (held, held) }
        // Sorted binary search limits work to two possible nearest neighbors
        // even in long projects.
        var lo = 0, hi = magnets.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if magnets[mid] < clamped { lo = mid + 1 } else { hi = mid }
        }
        let nearby = [lo - 1, lo].filter { magnets.indices.contains($0) }.map { magnets[$0] }
        if let best = nearby.min(by: { distance($0) == distance($1) ? $0 < $1 : distance($0) < distance($1) }),
           distance(best) <= 7 { return (best, best) }
        return (clamped, nil)
    }

    public func changedClip(at tick: Int64) -> Clip? {
        guard bounds.contains(tick) else { return nil }
        var result = clip
        let delta = tick - origin
        switch edge {
        case .leading:
            result.timelineStartTicks = tick
            result.sourceDurationTicks -= delta
            if !clip.reversed { result.sourceStartTicks += delta }
        case .trailing:
            result.sourceDurationTicks += delta
            if clip.reversed { result.sourceStartTicks -= delta }
        }
        return result
    }
}

public extension Project {
    /// Recompute admission against the current project; an altered selected
    /// clip or changed neighbor bounds must never accept a stale gesture.
    mutating func applyDirectTrim(_ plan: DirectTrimPlan, at tick: Int64) throws {
        guard let current = DirectTrimPlan(project: self, clipID: plan.clip.id, edge: plan.edge),
              current == plan, let next = plan.changedClip(at: tick),
              let index = clips.firstIndex(where: { $0.id == plan.clip.id }) else {
            throw TimelineError.trimOutsideClip
        }
        guard next != clips[index] else { return }
        var candidate = self
        candidate.clips[index] = next
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
    }
}

/// Incremental, sub-point gesture accumulator. Slow drags increase effective
/// precision without jumping when the gain changes. A true 600 Hz timeline
/// tick is the finest editable interval; rendered frames follow their clock.
public struct PrecisionTrimDrag: Sendable {
    public private(set) var position: Double
    public private(set) var previousX: Double
    public private(set) var previousTime: Double
    public private(set) var heldMagnet: Int64?
    public private(set) var fine = false

    public init(origin: Int64, x: Double, time: Double) {
        position = Double(origin); previousX = x; previousTime = time
    }

    public mutating func update(x: Double, time: Double, pointsPerTick: Double,
                                plan: DirectTrimPlan, magnet: Bool = true) -> Int64 {
        guard x.isFinite, time.isFinite, pointsPerTick.isFinite, pointsPerTick > 0,
              time >= previousTime else { return plan.origin }
        let dx = x - previousX
        let dt = max(0.001, time - previousTime)
        let speed = abs(dx) / dt
        // Hysteresis prevents continuous gear switching near the threshold.
        if fine { if speed > 100 { fine = false } }
        else if speed < 35 { fine = true }
        let gain = fine ? min(0.1, pointsPerTick) : 1
        position += dx * gain / pointsPerTick
        position = min(Double(plan.bounds.upperBound), max(Double(plan.bounds.lowerBound), position))
        previousX = x; previousTime = time
        let tick = Int64(exactly: position.rounded()) ?? plan.bounds.upperBound
        let result = plan.resolve(proposed: tick, pointsPerTick: pointsPerTick / gain,
                                  held: heldMagnet, magnet: magnet)
        heldMagnet = result.snapped
        return result.tick
    }
}

/// Local ruler reflects actual editable ticks rather than decorative marks.
/// Fine mode shows the precise 600 Hz source clock without changing layout.
public struct TrimRulerWindow:Equatable,Sendable {
    public let strideTicks:Int64
    public let marks:[Int64?]
    public var halfSpanMilliseconds:Double { 4 * Double(strideTicks) * 1000 / Double(Project.timescale) }

    public init(center:Int64,bounds:ClosedRange<Int64>,pointsPerTick:Double,fine:Bool) {
        let target = pointsPerTick.isFinite && pointsPerTick>0 ? min(6_000_000,max(1,5/pointsPerTick)) : 1
        let power=pow(10,floor(log10(target)))
        let ratio=target/power
        let quantized=(ratio<1.5 ? 1 : ratio<3.5 ? 2 : ratio<7.5 ? 5 : 10)*power
        strideTicks=fine ? 1 : max(1,Int64(quantized))
        let step=strideTicks
        marks=(-4...4).map { offset in
            let (tick,overflow)=center.addingReportingOverflow(Int64(offset)*step)
            return !overflow && bounds.contains(tick) ? tick : nil
        }
    }
}
