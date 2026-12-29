import Foundation

public enum MotionPreset: String, Codable, CaseIterable, Sendable {
    case pushIn, pullOut, driftLeft, driftRight, driftUp, driftDown, punch, custom
}

public struct ClipMotion: Codable, Equatable, Sendable {
    public let preset: MotionPreset
    public let sourceStartTicks: Int64
    public let sourceEndTicks: Int64
    public let curve: CameraCurve?

    public init(preset: MotionPreset, sourceStartTicks: Int64, sourceEndTicks: Int64, curve: CameraCurve? = nil) {
        self.preset = preset
        self.sourceStartTicks = sourceStartTicks
        self.sourceEndTicks = sourceEndTicks
        self.curve = curve
    }

    var hasValidCurve: Bool {
        guard preset == .custom else { return curve == nil }
        guard let curve, sourceStartTicks >= 0, sourceEndTicks > sourceStartTicks else { return false }
        let length = sourceEndTicks - sourceStartTicks
        let ticks = curve.points.map { CameraCurve.tick(for: $0.position, length: length) }
        return zip(ticks, ticks.dropFirst()).allSatisfy { $0.0 < $0.1 }
    }
}

public extension Project {
    /// Apply a single editable path. Preserve the existing source anchor when
    /// editing a previously authored path after a trim or split.
    mutating func setCameraCurve(clipID: UUID, curve: CameraCurve) throws {
        try validate()
        guard let i = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[i]
        let previous = clip.motion.flatMap { $0.preset == .custom ? $0 : nil }
        var next = self
        next.clips[i].motion = ClipMotion(preset: .custom,
            sourceStartTicks: previous?.sourceStartTicks ?? clip.sourceStartTicks,
            sourceEndTicks: previous?.sourceEndTicks ?? clip.sourceStartTicks + clip.sourceDurationTicks,
            curve: curve)
        try next.validate()
        self = next
    }

    /// Applying a preset re-anchors the move to the current source selection.
    /// Editing the same shot later retains the original curve until reapplied.
    mutating func setMotion(clipID: UUID, preset: MotionPreset?) throws {
        guard preset != .custom else { throw TimelineError.invalidMotion }
        try validate()
        guard let i = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[i]
        var next = self
        next.clips[i].motion = preset.map {
            ClipMotion(preset: $0, sourceStartTicks: clip.sourceStartTicks,
                       sourceEndTicks: clip.sourceStartTicks + clip.sourceDurationTicks)
        }
        try next.validate()
        self = next
    }
}

/// A bounded set of linear ramps shared by preview and export. Offsets move
/// the image in units of its fitted size. The scale leaves enough headroom
/// for a drift to keep the original fitted rectangle covered throughout.
public struct MotionPath: Sendable {
    public struct Pose: Equatable, Sendable {
        public let zoom, x, y: Double
    }

    private struct Knot: Sendable {
        let tick: Int64  // relative to this clip, possibly negative after trim
        let pose: Pose
    }

    private let knots: [Knot]
    private let timeMap: ClipTimeMap
    public let timelineStartTicks: Int64
    public let interiorCuts: [Int64]

    public init?(clip: Clip) {
        guard let map = clip.timeMap, let motion = clip.motion, motion.sourceStartTicks >= 0,
              motion.sourceStartTicks <= clip.sourceStartTicks,
              clip.sourceDurationTicks > 0, clip.timelineStartTicks >= 0,
              map.timelineDuration <= Int64.max - clip.timelineStartTicks,
              clip.sourceDurationTicks <= Int64.max - clip.sourceStartTicks,
              motion.sourceEndTicks >= clip.sourceStartTicks + clip.sourceDurationTicks, motion.hasValidCurve
        else { return nil }
        let offset = clip.sourceStartTicks - motion.sourceStartTicks
        let length = motion.sourceEndTicks - motion.sourceStartTicks
        // The quick punch lands in at most 100 ms then settles by 800 ms.
        let duration = motion.preset == .punch ? min(length, 480) : length
        var points: [Knot] = []
        if let curve = motion.curve {
            points = curve.points.map { key in
                Knot(tick: CameraCurve.tick(for: key.position, length: length) - offset,
                     pose: key.pose)
            }
        } else {
            for i in Int64(0)...8 {
                // Divide first to avoid overflowing the source clock.
                let tick = (duration / 8) * i + (duration % 8) * i / 8
                if points.last?.tick == tick - offset { continue }
                let t = Double(tick) / Double(duration)
                let ease = t * t * (3 - 2 * t)
                let shift = (2 * ease - 1) * 0.10
                let pose: Pose
                switch motion.preset {
                case .pushIn:     pose = Pose(zoom: 1 + 0.22 * ease, x: 0, y: 0)
                case .pullOut:    pose = Pose(zoom: 1.22 - 0.22 * ease, x: 0, y: 0)
                case .driftLeft:  pose = Pose(zoom: 1.22, x: -shift, y: 0)
                case .driftRight: pose = Pose(zoom: 1.22, x: shift, y: 0)
                case .driftUp:    pose = Pose(zoom: 1.22, x: 0, y: -shift)
                case .driftDown:  pose = Pose(zoom: 1.22, x: 0, y: shift)
                case .custom: return nil // validated custom paths use the branch above
                case .punch:
                    let decay = min(1, (1 - t) * 8 / 7)
                    pose = Pose(zoom: tick == 0 ? 1 : 1 + 0.35 * decay * decay, x: 0, y: 0)
                }
                points.append(Knot(tick: tick - offset, pose: pose))
            }
        }
        knots = points
        timelineStartTicks = clip.timelineStartTicks
        timeMap = map
        var cuts = Set(points.compactMap { point -> Int64? in
            guard point.tick > 0, point.tick < clip.sourceDurationTicks,
                  let cut = map.timelineBoundary(atSourceTick: clip.sourceStartTicks + point.tick),
                  cut >= map.timelineStart, cut < map.timelineEnd else { return nil }
            return cut
        })
        // A projected source knot can lie between output ticks at non-unit
        // speed. Bracket it so linear native ramps remain exact on integer
        // frame ticks. Native rate spans already split at rate changes.
        if motion.preset == .custom, !map.isUnitSpeed {
            for cut in Array(cuts) where cut < map.timelineEnd - 1 { cuts.insert(cut + 1) }
        }
        cuts.remove(map.timelineStart)
        interiorCuts = cuts.sorted()
    }

    /// A cut introduced by another track or a transition can land partway
    /// through a ramp, including between ticks for delayed native tracks.
    public func pose(elapsedTicks: Double) -> Pose {
        let bounded = elapsedTicks.isFinite ? min(Double(timeMap.timelineDuration), max(0, elapsedTicks)) : 0
        let elapsedTicks = timeMap.sourceOffset(elapsedTimelineTicks: bounded) ?? 0
        var left = knots[0]
        for right in knots.dropFirst() {
            if elapsedTicks < Double(right.tick) {
                let progress = max(0, (elapsedTicks - Double(left.tick)) / Double(right.tick - left.tick))
                func interpolate(_ a: Double, _ b: Double) -> Double { a + progress * (b - a) }
                return Pose(zoom: interpolate(left.pose.zoom, right.pose.zoom),
                            x: interpolate(left.pose.x, right.pose.x),
                            y: interpolate(left.pose.y, right.pose.y))
            }
            left = right
        }
        return left.pose
    }
}
