// SPDX-License-Identifier: MIT
import Foundation

/// Lightweight geometry for one read-only visible interval. A dense lane
/// uses one drawing surface for sub-8-point clips. Wider clips keep their
/// individual labels, waveform tasks, hover and interaction affordances.
public struct TimelineLaneWindow: Sendable {
    public struct Span: Sendable {
        public let id: UUID
        public let assetID: UUID
        public let left: Double
        public let right: Double
    }

    public private(set) var narrow: [Span] = []
    public private(set) var blocks: [TimelinePresentationIndex.Entry] = []
    public private(set) var gaps: [TimelinePresentationIndex.Gap] = []

    public init(_ lane: TimelinePresentationIndex.Lane, viewport: TimelineViewport, lower: Double, upper: Double) {
        let visible = TimelineNavigationPlan.covering(viewport, left: lower, right: upper)
        guard !visible.isEmpty else { return }
        for item in lane.entries(in: visible) {
            let start = viewport.x(forTick: item.range.lowerBound)
            let end = viewport.x(forTick: item.range.upperBound)
            guard end > lower, start < upper, end > start else { continue }
            // Measure duration directly. Subtracting separately rounded point
            // positions can turn the same 8-point clip into a thin line after a move.
            if viewport.x(forTick: item.range.upperBound - item.range.lowerBound) < 8 {
                narrow.append(Span(id: item.id, assetID: item.clip.assetID,
                                   left: max(lower, start), right: min(upper, end)))
            } else {
                blocks.append(item)
            }
        }
        // A shorter gap is still visible as empty space between exact blocks.
        for gap in lane.gaps(in: visible) {
            let start = viewport.x(forTick: gap.range.lowerBound)
            let end = viewport.x(forTick: gap.range.upperBound)
            let width = start >= lower && end <= upper
                ? viewport.x(forTick: gap.range.upperBound - gap.range.lowerBound)
                : min(upper, end) - max(lower, start)
            if width >= 8 { gaps.append(gap) }
        }
    }
}

public extension TimelinePresentationIndex.Lane {
    /// Search actual point coordinates. Rounding a tap to the nearest tick
    /// before hit-testing can move it across a cut or into an adjacent gap.
    func entry(atX x: Double, in viewport: TimelineViewport) -> TimelinePresentationIndex.Entry? {
        guard x.isFinite, x >= 0, x < viewport.contentWidth else { return nil }
        var lower = 0, upper = entries.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if viewport.x(forTick: entries[middle].range.upperBound) <= x {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        guard lower < entries.count, viewport.x(forTick: entries[lower].range.lowerBound) <= x else { return nil }
        return entries[lower]
    }
}
