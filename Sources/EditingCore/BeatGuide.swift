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
        guard !sourceClip.reversed, sourceClip.track >= 0, let map = sourceClip.timeMap else { return nil }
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
            guard let absolute = map.timelineBoundary(atSourceTick: map.sourceStart + offset),
                  absolute >= map.timelineStart, absolute < map.timelineEnd else { return nil }
            projected.append(absolute)
        }
        projected.sort()
        var unique: [Int64] = []
        unique.reserveCapacity(projected.count)
        for tick in projected where unique.last != tick { unique.append(tick) }

        // A variable-rate timeline has no single meaningful BPM; the real
        // projected onset positions remain valid. Constant curves can report BPM.
        let rate: Double?
        if let plan = sourceClip.velocityPlan {
            rate = plan.pieces.count == 1 ? Double(plan.sourceDuration) / Double(plan.timelineDuration) : nil
        } else { rate = Double(sourceClip.playbackSpeed?.rawValue ?? 100) / 100 }
        let projectedBPM = rate.flatMap { r in analysis.estimatedBPM.map { $0 * r } }
        if let projectedBPM, !projectedBPM.isFinite { return nil }
        self.sourceClip = sourceClip
        self.timelineTicks = unique
        self.estimatedBPM = projectedBPM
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

    /// Nearest actually observed beat that can split this target exactly.
    /// Search outward in distance order; ties favor the earlier beat.
    /// Incompatible speed-grid markers remain visible for navigation.
    public func nearestCuttable(to tick: Int64, within maxDistance: Int64, inside target: Clip) -> Int64? {
        guard tick >= 0, maxDistance >= 0 else { return nil }
        let candidates = markers(inside: target)
        guard !candidates.isEmpty else { return nil }
        let pivot = min(candidates.endIndex, max(candidates.startIndex, firstIndex(for: tick, strictlyAfter: false)))
        var earlier = pivot - 1
        var later = pivot
        while earlier >= candidates.startIndex || later < candidates.endIndex {
            // Ordered subtraction is exact: both tick and markers are nonnegative.
            let leftDistance = earlier >= candidates.startIndex ? tick - candidates[earlier] : nil
            let rightDistance = later < candidates.endIndex ? candidates[later] - tick : nil
            let marker: Int64
            if let leftDistance, leftDistance <= maxDistance,
               rightDistance.map({ leftDistance <= $0 }) ?? true {
                marker = candidates[earlier]
                earlier -= 1
            } else if let rightDistance, rightDistance <= maxDistance {
                marker = candidates[later]
                later += 1
            } else {
                break
            }
            if permitsCut(at: marker, inside: target) { return marker }
        }
        return nil
    }

    /// Observed markers strictly inside the target, retaining the original
    /// timeline timestamps. A slice avoids copying the complete beat guide.
    public func markers(inside target: Clip) -> ArraySlice<Int64> {
        guard let end = Self.validEnd(of: target) else { return timelineTicks[0..<0] }
        let first = firstIndex(for: target.timelineStartTicks, strictlyAfter: true)
        let pastLast = firstIndex(for: end, strictlyAfter: false)
        guard first < pastLast else { return timelineTicks[0..<0] }
        return timelineTicks[first..<pastLast]
    }

    /// Preflight the exact cut without mutating the project or rounding to a
    /// nearby source boundary. The project still validates the final edit.
    public func permitsCut(at marker: Int64, inside target: Clip) -> Bool {
        guard nearest(to: marker, within: 0, inside: target) == marker,
              let map = target.timeMap,
              target.playbackSpeed?.alignsTimelineOffset(marker-map.timelineStart) ?? true,
              let left = map.sourceRange(forTimelineRange: map.timelineStart..<marker),
              let right = map.sourceRange(forTimelineRange: marker..<map.timelineEnd)
        else { return false }
        if let plan = target.velocityPlan {
            guard let pieces = plan.split(atTimelineOffset: marker-map.timelineStart) else { return false }
            return pieces.left.sourceDuration == left.upperBound-left.lowerBound && pieces.right.sourceDuration == right.upperBound-right.lowerBound
        }
        return true
    }

    /// The rhythm strip is on the output clock, including constant and
    /// variable speed. Never use the original source duration as denominator.
    public func fraction(of marker: Int64) -> Double? {
        guard let map = sourceClip.timeMap, marker >= map.timelineStart,
              marker < map.timelineEnd, map.timelineEnd > map.timelineStart else { return nil }
        return Double(marker-map.timelineStart)/Double(map.timelineEnd-map.timelineStart)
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
        guard clip.track >= 0 else { return nil }
        return clip.timeMap?.timelineEnd
    }
}
