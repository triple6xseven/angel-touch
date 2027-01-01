import Foundation

/// A drag previews one exact clip against an immutable set of occupied lanes.
/// Never shift another clip, invent a track, or change source timestamps.
public struct DirectMovePlan: Equatable, Sendable {
    public struct Placement: Equatable, Sendable {
        public let track: Int
        public let start: Int64
        public let magnet: Bool
    }
    private struct Occupant: Equatable, Sendable {
        let start: Int64
        let end: Int64
    }
    public let clip: Clip
    public let tracks: [Int]
    private let occupied: [Int: [Occupant]]
    private let projectEnd: Int64
    private let magnetStarts: [Int64]

    public init?(project: Project, clipID: UUID) {
        guard (try? project.validate()) != nil,
              let clip = project.clips.first(where: { $0.id == clipID }) else { return nil }
        self.clip = clip
        projectEnd = project.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        tracks = Array(Set(project.clips.map(\.track))).sorted()
        occupied = Dictionary(grouping: project.clips.filter { $0.id != clipID }, by: \.track)
            .mapValues { clips in
                clips.map { Occupant(start: $0.timelineStartTicks, end: $0.timelineStartTicks + $0.timelineDurationTicks) }
                    .sorted { $0.start < $1.start }
            }
        // Every other clip's cut is an alignment point, not just cuts on
        // the destination track. Precompute possible leading positions
        // for either edge once, excluding the moving clip itself.
        let length = clip.timelineDurationTicks
        let latest = Int64.max - length
        var starts: Set<Int64> = [0]
        for lane in occupied.values {
            for item in lane {
                for cut in [item.start, item.end] {
                    if cut <= latest { starts.insert(cut) }
                    if cut >= length { starts.insert(cut - length) }
                }
            }
        }
        magnetStarts = starts.sorted()
    }

    private func legal(_ start: Int64, track: Int) -> Bool {
        guard tracks.contains(track), start >= 0, start <= Int64.max - clip.timelineDurationTicks else { return false }
        return blocker(at: start, lane: occupied[track] ?? []) == nil
    }

    private func blocker(at start: Int64, lane: [Occupant]) -> Occupant? {
        let end = start + clip.timelineDurationTicks
        var lo = 0, hi = lane.count
        while lo < hi {
            let mid = lo + (hi-lo)/2
            if lane[mid].end <= start { lo = mid + 1 } else { hi = mid }
        }
        guard lo < lane.count, lane[lo].start < end else { return nil }
        return lane[lo]
    }

    private func lowerBound(_ tick: Int64) -> Int {
        var lo = 0, hi = magnetStarts.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if magnetStarts[mid] < tick { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// A named GAP is the exact current empty interval, not merely a legal
    /// start. Unlike a free drag, this action cannot consume time outside it.
    public func placement(inGap gap: Range<Int64>, track: Int) -> Placement? {
        guard tracks.contains(track), gap.lowerBound >= 0,
              gap.upperBound - gap.lowerBound >= clip.timelineDurationTicks else { return nil }
        var lane = occupied[track] ?? []
        let clipEnd = clip.timelineStartTicks + clip.timelineDurationTicks
        if clip.track == track { lane.append(Occupant(start: clip.timelineStartTicks, end: clipEnd)) }
        lane.sort { $0.start < $1.start }
        var cursor: Int64 = 0
        for item in lane {
            if cursor < item.start, gap == cursor..<item.start {
                return placement(start: gap.lowerBound, track: track, pointsPerTick: 1, magnet: false)
            }
            cursor = max(cursor,item.end)
        }
        guard cursor < projectEnd, gap == cursor..<projectEnd else { return nil }
        return placement(start: gap.lowerBound, track: track, pointsPerTick: 1, magnet: false)
    }

    /// Map a physical drag sample to the immutable timeline grid. Both the
    /// live preview and the final release must use this same resolver.
    public func placement(horizontalPoints: Double, verticalPoints: Double,
                          pointsPerTick: Double, laneStride: Double,
                          magnet: Bool = true, held: Placement? = nil) -> Placement? {
        guard horizontalPoints.isFinite, verticalPoints.isFinite,
              pointsPerTick.isFinite, pointsPerTick > 0,
              laneStride.isFinite, laneStride > 0,
              let sourceLane = tracks.firstIndex(of: clip.track) else { return nil }
        // A stationary long press (or returning exactly to the origin) must
        // not create a move simply because a neighboring cut is nearby.
        if horizontalPoints == 0, verticalPoints == 0 {
            return .init(track: clip.track, start: clip.timelineStartTicks, magnet: false)
        }
        let offset = (verticalPoints / laneStride).rounded()
        guard offset.isFinite, offset >= -Double(sourceLane),
              offset < Double(tracks.count - sourceLane) else { return nil }
        let destination = sourceLane + Int(offset)
        let raw = Double(clip.timelineStartTicks) + horizontalPoints / pointsPerTick
        guard raw.isFinite else { return nil }
        let start = Int64(exactly: max(0, raw.rounded())) ?? Int64.max
        return placement(start: start, track: tracks[destination],
                         pointsPerTick: pointsPerTick, magnet: magnet, held: held)
    }

    /// Snap either edge to a cut on any track or project start.
    /// Only the destination lane determines collisions; no ripple or source edit.
    public func placement(start: Int64, track: Int, pointsPerTick: Double,
                          magnet: Bool = true, held: Placement? = nil) -> Placement? {
        guard tracks.contains(track), pointsPerTick.isFinite, pointsPerTick > 0 else { return nil }
        let raw = min(Int64.max - clip.timelineDurationTicks, max(0, start))
        func distance(_ a: Int64) -> Double { Double(a >= raw ? a - raw : raw - a) * pointsPerTick }
        if magnet, let held, held.track == track, held.magnet, legal(held.start, track: track), distance(held.start) <= 12 { return held }
        if magnet {
            let lane = occupied[track] ?? []
            let pivot = lowerBound(raw)
            // Walk in each direction only as far as the screen-space radius.
            // An occupied clip invalidates a continuous range of candidate
            // starts; jump over that range instead of examining every cut.
            func nearest(forward: Bool) -> Int64? {
                var i = forward ? pivot : pivot - 1
                while magnetStarts.indices.contains(i) {
                    let candidate = magnetStarts[i]
                    guard distance(candidate) <= 7 else { return nil }
                    guard let blocked = blocker(at: candidate, lane: lane) else { return candidate }
                    if forward {
                        i = lowerBound(blocked.end)
                    } else {
                        guard blocked.start >= clip.timelineDurationTicks else { return nil }
                        let lastLegal = blocked.start - clip.timelineDurationTicks
                        i = lowerBound(lastLegal + 1) - 1
                    }
                }
                return nil
            }
            if let best = [nearest(forward: false), nearest(forward: true)].compactMap({ $0 })
                .min(by: { distance($0) == distance($1) ? $0 < $1 : distance($0) < distance($1) }) {
                return .init(track: track, start: best, magnet: true)
            }
        }
        return legal(raw, track: track) ? .init(track: track, start: raw, magnet: false) : nil
    }
}

public extension Project {
    mutating func applyDirectMove(_ plan: DirectMovePlan, placement: DirectMovePlan.Placement) throws {
        guard let current = DirectMovePlan(project: self, clipID: plan.clip.id), current == plan,
              current.placement(start: placement.start, track: placement.track, pointsPerTick: 1, magnet: false) != nil,
              let i = clips.firstIndex(where: { $0.id == plan.clip.id }) else { throw TimelineError.overlappingClips }
        let original = clips[i]
        guard original.track != placement.track || original.timelineStartTicks != placement.start else { return }
        var candidate = self
        candidate.clips[i].track = placement.track
        candidate.clips[i].timelineStartTicks = placement.start
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
    }
}
