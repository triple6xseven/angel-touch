// SPDX-License-Identifier: MIT
import Foundation

/// Stateless navigation math. The host still owns selection, seeking and playback.
public enum TimelineNavigationPlan {
    public static let stepTicks = Int64(Project.timescale) / 30
    public static let maximumZoom = 64.0

    /// Strict next or previous composition boundary, including an off-grid endpoint.
    public static func step(from tick: Int64, forward: Bool, duration: Int64) -> Int64 {
        let end = max(0, duration)
        let now = max(0, min(end, tick))
        if !forward { return (max(0, now - 1) / stepTicks) * stepTicks }
        return now + min(end - now, stepTicks - now % stepTicks)
    }

    public static func focus(_ range: Range<Int64>, duration: Int64) -> Double {
        guard range.lowerBound >= 0, range.upperBound <= duration, !range.isEmpty else { return 1 }
        return min(maximumZoom, Double(duration) / Double(range.upperBound - range.lowerBound))
    }

    public static func offset(viewport: TimelineViewport, tick: Int64, anchor: Double = 0.5) -> Double {
        let point = viewport.x(forTick: tick)
        let shift = viewport.viewportWidth * min(1, max(0, anchor))
        return min(viewport.contentWidth - viewport.viewportWidth, max(0, point - shift))
    }

    /// Enclose fractional edges before the exact point-space intersection.
    public static func covering(_ viewport: TimelineViewport, left: Double, right: Double) -> Range<Int64> {
        guard left.isFinite, right.isFinite, right > left, right > 0, left < viewport.contentWidth else { return 0..<0 }
        let lo = viewport.tick(atX: left)
        let hi = viewport.tick(atX: right)
        let start = viewport.x(forTick: lo) > left && lo > 0 ? lo - 1 : lo
        let end = viewport.x(forTick: hi) < right && hi < viewport.durationTicks ? hi + 1 : hi
        return start..<max(start, end)
    }
}
