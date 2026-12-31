// SPDX-License-Identifier: MIT
import Foundation

public struct TimelineSnapTarget: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case marker(UUID), playhead, cut

        fileprivate var priority: Int {
            switch self {
            case .marker: return 0
            case .playhead: return 1
            case .cut: return 2
            }
        }
    }

    public let tick: Int64
    public let kind: Kind

    /// Binary search in the presentation index. A client making a single
    /// request per tap need only compare the two cuts bracketing the tap.
    static func near(_ tick: Int64, cuts: [Int64]) -> ArraySlice<Int64> {
        var low = 0, high = cuts.count
        while low < high {
            let mid = low + (high - low) / 2
            if cuts[mid] < tick { low = mid + 1 } else { high = mid }
        }
        return cuts[max(0, low - 1)..<min(cuts.count, low + 1)]
    }
}

public extension TimelineEditSession {
    /// Ties prefer a named marker, then the playhead, then a cut. Within
    /// each kind prefer the earlier tick. Same-tick notes keep list order.
    /// Callers supply ascending cut ticks from the current project.
    mutating func snap(to tick: Int64, cuts: [Int64], playhead: Int64, tolerance: Int64) -> Int64 {
        let tick = min(duration, max(0, tick))
        return closest(to: tick, cuts: cuts, playhead: playhead, tolerance: tolerance) { abs($0 - tick) }
    }

    /// The ruler's hit radius belongs to screen space. Only round the unsnapped
    /// position for the eventual seek, never the radius or the tap distance.
    mutating func snap(atX x: Double, in viewport: TimelineViewport, cuts: [Int64],
                       playhead: Int64, radius: Double) -> Int64 {
        let tick = min(duration, viewport.tick(atX: x))
        guard x.isFinite, radius.isFinite, radius >= 0, viewport.durationTicks == duration else {
            lastSnap = nil
            return tick
        }
        return closest(to: tick, cuts: cuts, playhead: playhead, tolerance: radius) {
            abs(viewport.x(forTick: $0) - x)
        }
    }

    private mutating func closest<Distance: Comparable>(to tick: Int64, cuts: [Int64], playhead: Int64,
                                                        tolerance: Distance, metric: (Int64) -> Distance) -> Int64 {
        lastSnap = nil
        guard snapEnabled else { return tick }
        let limit = duration
        var best: TimelineSnapTarget?
        func consider(_ point: Int64, _ kind: TimelineSnapTarget.Kind) {
            guard (0...limit).contains(point) else { return }
            let distance = metric(point)
            guard distance <= tolerance else { return }
            if let current = best {
                let prior = (metric(current.tick), current.kind.priority, current.tick)
                guard (distance, kind.priority, point) < prior else { return }
            }
            best = TimelineSnapTarget(tick: point, kind: kind)
        }
        for marker in markers { consider(marker.tick, .marker(marker.id)) }
        consider(playhead, .playhead)
        for cut in TimelineSnapTarget.near(tick, cuts: cuts) { consider(cut, .cut) }
        lastSnap = best
        return best?.tick ?? tick
    }

    /// Manual steps bypass snap, even one tick away from a magnet.
    mutating func nudge(_ tick: Int64, by delta: Int64) -> Int64 {
        lastSnap = nil
        let (next, overflow) = min(duration, max(0, tick)).addingReportingOverflow(delta)
        return overflow ? duration : min(duration, max(0, next))
    }
}
