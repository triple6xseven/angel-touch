// SPDX-License-Identifier: MIT

/// Enumerates half-open active intervals using ordered endpoints, without
/// rescanning every layer at every cut. Times are compared directly (the
/// native adapter uses CMTime, not a rounded floating-point clock).
public enum BoundarySweep {
    public struct Span<Time: Comparable> {
        public let start: Time
        public let end: Time

        public init(start: Time, end: Time) {
            self.start = start
            self.end = end
        }
    }

    private struct Edge<Time: Comparable> {
        let time: Time
        let index: Int?
        let begins: Bool
    }

    /// The callback receives indices into the original spans. Its stack is
    /// ordered by the supplied strict priority, with input order as final tie
    /// breaker. Empty intervals are emitted too, enabling an explicit plate.
    /// The domain clips all spans and extra cuts. An invalid domain is empty.
    public static func forEach<Time: Comparable>(
        from start: Time, to end: Time, spans: [Span<Time>], extraCuts: [Time] = [],
        orderedBefore: (Int, Int) -> Bool,
        visit: (Time, Time, [Int]) throws -> Void
    ) rethrows {
        guard start < end else { return }
        var edges = [Edge(time: start, index: nil, begins: false),
                     Edge(time: end, index: nil, begins: false)]
        for (index, span) in spans.enumerated() {
            let left = max(start, span.start)
            let right = min(end, span.end)
            guard left < right else { continue }
            edges.append(Edge(time: left, index: index, begins: true))
            edges.append(Edge(time: right, index: index, begins: false))
        }
        for cut in extraCuts where start < cut && cut < end {
            edges.append(Edge(time: cut, index: nil, begins: false))
        }
        edges.sort { $0.time < $1.time }
        var active = Set<Int>()
        var stack: [Int] = []
        var cursor = start
        var i = 0
        while i < edges.count {
            let boundary = edges[i].time
            if cursor < boundary {
                try visit(cursor, boundary, stack)
            }
            var changed = false
            // Batch equal endpoints before the next interval. For a valid
            // span, its own start and end cannot be at this same boundary.
            repeat {
                let edge = edges[i]
                if let index = edge.index {
                    if edge.begins { active.insert(index) }
                    else { active.remove(index) }
                    changed = true
                }
                i += 1
            } while i < edges.count && edges[i].time == boundary
            if changed && boundary < end {
                stack = active.sorted { lhs, rhs in
                    if orderedBefore(lhs, rhs) { return true }
                    if orderedBefore(rhs, lhs) { return false }
                    return lhs < rhs
                }
            }
            cursor = boundary
        }
    }
}
