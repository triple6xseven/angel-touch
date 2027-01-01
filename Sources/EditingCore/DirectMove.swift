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
    }

    private func legal(_ start: Int64, track: Int) -> Bool {
        guard tracks.contains(track), start >= 0, start <= Int64.max - clip.timelineDurationTicks else { return false }
        let end = start + clip.timelineDurationTicks
        let lane = occupied[track] ?? []
        var lo = 0, hi = lane.count
        while lo < hi {
            let mid = lo + (hi-lo)/2
            if lane[mid].end <= start { lo = mid + 1 } else { hi = mid }
        }
        return lo == lane.count || lane[lo].start >= end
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

    /// Snap either edge to the preceding/following clip or project start.
    /// Other placements must be legal; a collision is not a request to ripple.
    public func placement(start: Int64, track: Int, pointsPerTick: Double,
                          magnet: Bool = true, held: Placement? = nil) -> Placement? {
        guard tracks.contains(track), pointsPerTick.isFinite, pointsPerTick > 0 else { return nil }
        let raw = min(Int64.max - clip.timelineDurationTicks, max(0, start))
        func distance(_ a: Int64) -> Double { Double(a >= raw ? a - raw : raw - a) * pointsPerTick }
        if magnet, let held, held.track == track, held.magnet, distance(held.start) <= 12, legal(held.start, track: track) { return held }
        if magnet {
            let lane = occupied[track] ?? []
            var candidates: [Int64] = [0]
            // Candidate starts near the requested leading or trailing edge.
            for target in [raw, raw + clip.timelineDurationTicks] {
                var lo = 0, hi = lane.count
                while lo < hi {
                    let mid = lo + (hi-lo)/2
                    if lane[mid].end < target { lo = mid + 1 } else { hi = mid }
                }
                for i in [lo-1, lo, lo+1] where lane.indices.contains(i) {
                    let item = lane[i]
                    candidates.append(item.end)
                    if item.start >= clip.timelineDurationTicks { candidates.append(item.start - clip.timelineDurationTicks) }
                }
            }
            if let best = candidates.filter({ distance($0) <= 7 && legal($0, track: track) })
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
