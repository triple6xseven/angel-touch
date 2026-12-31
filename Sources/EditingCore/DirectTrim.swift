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
    /// The smallest exact boundary stride on the timeline clock.
    public let gridStep: Int64
    private let sourceStep: Int64

    /// A constant rational rate, including a one-piece Velocity plan, keeps
    /// the identical slope for both inward trims and legal source extension.
    /// Variable curves still use their explicit editor: no edge extrapolation.
    public init?(project: Project, clipID: UUID, edge: DirectTrimEdge) {
        guard (try? project.validate()) != nil,
              let clip = project.clips.first(where: { $0.id == clipID }),
              let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return nil }
        let sourceUnit: Int64, timelineUnit: Int64
        if let plan = clip.velocityPlan {
            guard plan.pieces.count == 1, let piece = plan.pieces.first else { return nil }
            sourceUnit = piece.sourceUnit; timelineUnit = piece.timelineUnit
        } else if let speed = clip.playbackSpeed {
            sourceUnit = Int64(speed.sourceUnits); timelineUnit = Int64(speed.timelineUnits)
        } else { sourceUnit = 1; timelineUnit = 1 }
        let start = clip.timelineStartTicks, end = start + clip.timelineDurationTicks
        let anchor = edge == .leading ? start : end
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
        // Whole rational groups only. A source coverage boundary not on
        // this grid may limit extension but must not round outward.
        func timelineCapacity(_ sourceTicks: Int64) -> Int64 {
            let (ticks, overflow) = (max(0,sourceTicks) / sourceUnit).multipliedReportingOverflow(by: timelineUnit)
            return overflow ? Int64.max : ticks
        }
        let availableBefore = timelineCapacity(clip.reversed ? sourceUpper - sourceEnd : clip.sourceStartTicks - sourceLower)
        let availableAfter = timelineCapacity(clip.reversed ? clip.sourceStartTicks - sourceLower : sourceUpper - sourceEnd)
        let others = project.clips.filter { $0.id != clipID }
        let prior = others.filter { $0.track == clip.track && $0.timelineStartTicks < start }
            .map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        let next = others.filter { $0.track == clip.track && $0.timelineStartTicks >= end }
            .map(\.timelineStartTicks).min() ?? Int64.max
        let low: Int64, high: Int64
        switch edge {
        case .leading:
            low = max(prior, start - min(start, availableBefore)); high = end - timelineUnit
        case .trailing:
            low = start + timelineUnit; high = min(next, end + min(availableAfter, Int64.max - end))
        }
        guard low <= anchor, anchor <= high else { return nil }
        let lower = anchor - (anchor - low) / timelineUnit * timelineUnit
        let upper = anchor + (high - anchor) / timelineUnit * timelineUnit
        let allowed = lower...upper
        self.clip = clip; self.edge = edge
        origin = anchor; gridStep = timelineUnit; sourceStep = sourceUnit
        bounds = allowed
        magnets = Array(Set(others.flatMap { [$0.timelineStartTicks, $0.timelineStartTicks + $0.timelineDurationTicks] }
            .filter { allowed.contains($0) && ($0 - anchor).isMultiple(of: timelineUnit) }
            + [anchor, allowed.lowerBound, allowed.upperBound])).sorted()
    }

    /// Nearest legal edge, with deterministic tie breaking and a wider
    /// release zone to prevent magnet flicker. Distances are in display
    /// points, so zoom changes the temporal capture radius, not feel.
    public func resolve(proposed: Int64, pointsPerTick: Double, held: Int64? = nil,
                        magnet: Bool = true) -> (tick: Int64, snapped: Int64?) {
        let clamped = min(bounds.upperBound, max(bounds.lowerBound, proposed))
        let floor = bounds.lowerBound + (clamped - bounds.lowerBound) / gridStep * gridStep
        let rounded: Int64
        if floor < bounds.upperBound, clamped-floor > gridStep-(clamped-floor) { rounded = floor+gridStep }
        else { rounded = floor }
        guard magnet, pointsPerTick.isFinite, pointsPerTick > 0 else { return (rounded, nil) }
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
        return (rounded, nil)
    }

    public func changedClip(at tick: Int64) -> Clip? {
        guard bounds.contains(tick), (tick-origin).isMultiple(of: gridStep) else { return nil }
        if tick == origin { return clip }
        var result = clip
        let timelineDelta = tick - origin
        let (delta,overflow) = (timelineDelta / gridStep).multipliedReportingOverflow(by: sourceStep)
        guard !overflow else { return nil }
        switch edge {
        case .leading:
            result.timelineStartTicks = tick
            result.sourceDurationTicks -= delta
            if !clip.reversed { result.sourceStartTicks += delta }
        case .trailing:
            result.sourceDurationTicks += delta
            if clip.reversed { result.sourceStartTicks -= delta }
        }
        if clip.velocityPlan != nil {
            let nextTimelineDuration = edge == .leading
                ? clip.timelineDurationTicks - timelineDelta : clip.timelineDurationTicks + timelineDelta
            guard let piece = VelocityPiece(sourceTicks: result.sourceDurationTicks, timelineTicks: nextTimelineDuration),
                  let plan = VelocityPlan(pieces: [piece]),
                  piece.sourceUnit == sourceStep, piece.timelineUnit == gridStep else { return nil }
            result.velocityPlan = plan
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

    public init(center:Int64,bounds:ClosedRange<Int64>,pointsPerTick:Double,fine:Bool,gridStep:Int64=1) {
        let target = pointsPerTick.isFinite && pointsPerTick>0 ? min(6_000_000,max(1,5/pointsPerTick)) : 1
        let power=pow(10,floor(log10(target)))
        let ratio=target/power
        let quantized=(ratio<1.5 ? 1 : ratio<3.5 ? 2 : ratio<7.5 ? 5 : 10)*power
        let grid=max(1,gridStep)
        strideTicks=fine ? grid : max(grid,Int64(quantized)/grid*grid)
        let step=strideTicks
        marks=(-4...4).map { offset in
            let (delta,deltaOverflow)=Int64(offset).multipliedReportingOverflow(by:step)
            guard !deltaOverflow else{return nil}
            let (tick,overflow)=center.addingReportingOverflow(delta)
            return !overflow && bounds.contains(tick) ? tick : nil
        }
    }
}
