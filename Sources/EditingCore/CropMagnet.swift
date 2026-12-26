import Foundation

/// A single edge in upright, normalized, top-left source coordinates.
public enum CropEdge: Equatable, Sendable {
    case left, top, right, bottom

    fileprivate var isLower: Bool { self == .left || self == .top }
}

/// Snap one crop boundary to the true source-pixel grid. The opposite boundary
/// is read-only and can itself be between pixels (e.g. a legacy saved crop).
public enum CropMagnet {
    /// Nearest legal grid coordinate. Out-of-image finite proposals are clamped.
    /// Exactly equidistant representable coordinates favor the larger index.
    /// Returns nil for invalid dimensions/coordinates or if there is no legal
    /// position retaining at least one source pixel between the boundaries.
    public static func position(proposed: Double, opposite: Double, edge: CropEdge,
                                pixelCount: Int) -> Double? {
        guard proposed.isFinite,
              let grid = Grid(pixelCount),
              let bounds = grid.bounds(opposite: opposite, edge: edge) else { return nil }
        let nearest = grid.nearestIndex(min(1, max(0, proposed)))
        return grid.coordinate(min(bounds.upperBound, max(bounds.lowerBound, nearest)))
    }

    /// Snap the current coordinate to its nearest legal source boundary, then
    /// move by signed pixel indices. Negative means up/left, positive down/right.
    /// Both move directions saturate at the legal bounds without integer overflow.
    public static func nudge(current: Double, opposite: Double, edge: CropEdge,
                             pixelCount: Int, delta: Int) -> Double? {
        guard current.isFinite, (0...1).contains(current),
              let grid = Grid(pixelCount),
              let bounds = grid.bounds(opposite: opposite, edge: edge) else { return nil }

        let snapped = min(bounds.upperBound, max(bounds.lowerBound, grid.nearestIndex(current)))
        let (moved, overflow) = snapped.addingReportingOverflow(delta)
        if overflow { return grid.coordinate(delta < 0 ? bounds.lowerBound : bounds.upperBound) }
        return grid.coordinate(min(bounds.upperBound, max(bounds.lowerBound, moved)))
    }

    private struct Grid {
        let count: Int
        let scale: Double

        init?(_ count: Int) {
            // Above 2^53 not all adjacent normalized source-pixel boundaries
            // have distinct representable Double coordinates.
            guard count > 0, UInt64(count) <= (UInt64(1) << 53) else { return nil }
            self.count = count
            self.scale = Double(count)
        }

        func coordinate(_ index: Int) -> Double { Double(index) / scale }

        /// Greatest actual representable grid boundary at/below v. A
        /// multiply-and-floor estimate alone is not reliable for e.g. 29/100,
        /// which can multiply back to just below 29. Correct against the very
        /// same division used to publish the coordinate, not an arbitrary epsilon.
        func floorIndex(_ v: Double) -> Int {
            var i = min(count, max(0, Int((v * scale).rounded(.down))))
            while i > 0 && coordinate(i) > v { i -= 1 }
            while i < count && coordinate(i + 1) <= v { i += 1 }
            return i
        }

        func nearestIndex(_ v: Double) -> Int {
            let below = floorIndex(v)
            guard below < count else { return count }
            let above = below + 1
            return v - coordinate(below) < coordinate(above) - v ? below : above
        }

        func bounds(opposite: Double, edge: CropEdge) -> ClosedRange<Int>? {
            guard opposite.isFinite, (0...1).contains(opposite) else { return nil }
            let below = floorIndex(opposite)
            if edge.isLower {
                // For legal index k, coordinate(k + 1) <= opposite.
                // This works identically with on-grid or off-grid opposite edges.
                guard below >= 1 else { return nil }
                return 0...(below - 1)
            }
            // For legal index k, coordinate(k - 1) >= opposite.
            let above = coordinate(below) == opposite ? below : below + 1
            guard above < count else { return nil }
            return (above + 1)...count
        }
    }
}
