// SPDX-License-Identifier: MIT
import Foundation

/// A temporary guide of observed audio onsets projected into project time.
/// This does not create, quantize, or extrapolate a beat grid. Keep the guide
/// only while its exact sourceClip snapshot is still present in the project.
public struct BeatGuide: Equatable, Sendable {
    public let sourceClip: Clip
    public let timelineTicks: [Int64]
    public let estimatedBPM: Double?

    /// Marker times are relative to the analyzed clip's already-selected source
    /// interval, not absolute asset times. Round only the small local offset;
    /// adding the (possibly very large) timeline origin stays exact in integers.
    /// An exact marker at the source endpoint or a valid in-range marker
    /// rounding to that endpoint is omitted. A raw marker beyond the source
    /// interval invalidates the guide, even if it would round to the endpoint.
    public init?(analysis: BeatAnalysis, sourceClip: Clip) {
        guard !sourceClip.reversed, let timelineEnd = Self.validEnd(of: sourceClip) else { return nil }
        if let bpm = analysis.estimatedBPM {
            guard bpm.isFinite, bpm > 0 else { return nil }
        }

        let scale = Double(Project.timescale)
        let durationSeconds = Double(sourceClip.sourceDurationTicks) / scale
        var projected: [Int64] = []
        projected.reserveCapacity(analysis.markers.count)
        for marker in analysis.markers {
            guard marker.time.isFinite, marker.time >= 0, marker.time <= durationSeconds,
                  marker.strength.isFinite, (0...1).contains(marker.strength) else { return nil }
            // Source time is half-open. Exclude its representable endpoint
            // before conversion; at Int64.max the endpoint's rounded Double
            // tick count can lie outside the Int64 conversion range.
            if marker.time == durationSeconds { continue }
            let scaled = marker.time * scale
            guard scaled.isFinite,
                  let offset = Int64(exactly: scaled.rounded(.toNearestOrAwayFromZero)),
                  offset >= 0, offset <= sourceClip.sourceDurationTicks else { return nil }
            if offset == sourceClip.sourceDurationTicks { continue }
            let (absolute, overflow) = sourceClip.timelineStartTicks.addingReportingOverflow(offset)
            guard !overflow, absolute >= sourceClip.timelineStartTicks, absolute < timelineEnd else { return nil }
            projected.append(absolute)
        }
        projected.sort()
        var unique: [Int64] = []
        unique.reserveCapacity(projected.count)
        for tick in projected where unique.last != tick { unique.append(tick) }

        self.sourceClip = sourceClip
        self.timelineTicks = unique
        self.estimatedBPM = analysis.estimatedBPM
    }

    /// Nearest observed marker within maxDistance ticks (inclusive), strictly
    /// inside the selected target clip. The target need not be the guide source.
    /// Equal-distance markers favor the earlier timeline position. No endpoints
    /// or synthesized markers are returned.
    public func nearest(to tick: Int64, within maxDistance: Int64, inside target: Clip) -> Int64? {
        guard tick >= 0, maxDistance >= 0, let end = Self.validEnd(of: target) else { return nil }
        let first = firstIndex(for: target.timelineStartTicks, strictlyAfter: true)
        let pastLast = firstIndex(for: end, strictlyAfter: false)
        guard first < pastLast else { return nil }

        let pivot = min(pastLast, max(first, firstIndex(for: tick, strictlyAfter: false)))
        var best: Int64?
        var bestDistance = maxDistance
        // At most the two neighbors surrounding the query can be the nearest.
        // Both candidate and query are nonnegative, so ordered subtraction
        // is exact even when their distance is Int64.max.
        if pivot > first {
            let earlier = timelineTicks[pivot - 1]
            let distance = tick >= earlier ? tick - earlier : earlier - tick
            if distance <= bestDistance { best = earlier; bestDistance = distance }
        }
        if pivot < pastLast {
            let later = timelineTicks[pivot]
            let distance = tick >= later ? tick - later : later - tick
            if distance <= maxDistance && (best == nil || distance < bestDistance) { best = later }
        }
        return best
    }

    public func previous(before tick: Int64) -> Int64? {
        let i = firstIndex(for: tick, strictlyAfter: false)
        return i > 0 ? timelineTicks[i - 1] : nil
    }

    public func next(after tick: Int64) -> Int64? {
        let i = firstIndex(for: tick, strictlyAfter: true)
        return i < timelineTicks.count ? timelineTicks[i] : nil
    }

    private func firstIndex(for tick: Int64, strictlyAfter: Bool) -> Int {
        var low = 0, high = timelineTicks.count
        while low < high {
            let mid = low + (high - low) / 2
            let value = timelineTicks[mid]
            if value < tick || (strictlyAfter && value == tick) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    /// Validate arithmetic in both source and timeline although the target
    /// may be a different asset. Asset-specific validation remains Project's job.
    private static func validEnd(of clip: Clip) -> Int64? {
        guard clip.sourceStartTicks >= 0, clip.timelineStartTicks >= 0,
              clip.sourceDurationTicks > 0, clip.track >= 0 else { return nil }
        let (_, sourceOverflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        let (end, timelineOverflow) = clip.timelineStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard !sourceOverflow, !timelineOverflow else { return nil }
        return end
    }
}
