// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class BoundarySweepTests: XCTestCase {
    private struct Interval: Equatable {
        let start: Int
        let end: Int
        let stack: [Int]
    }

    private typealias Span = BoundarySweep.Span<Int>

    private func reference(_ spans: [Span], cuts: [Int], end: Int, priorities: [Int]) -> [Interval] {
        let valid = spans.indices.filter { max(0, spans[$0].start) < min(end, spans[$0].end) }
        let boundaries = Set(cuts.filter { 0 < $0 && $0 < end } + [0, end] +
            valid.flatMap { [max(0, spans[$0].start), min(end, spans[$0].end)] }).sorted()
        return zip(boundaries, boundaries.dropFirst()).map { s, e in
            Interval(start: s, end: e, stack: valid.filter {
                spans[$0].start <= s && s < spans[$0].end
            }.sorted {
                priorities[$0] == priorities[$1] ? $0 < $1 : priorities[$0] > priorities[$1]
            })
        }
    }

    private func sweep(_ spans: [Span], cuts: [Int], end: Int, priorities: [Int]) -> [Interval] {
        var result: [Interval] = []
        BoundarySweep.forEach(from: 0, to: end, spans: spans, extraCuts: cuts,
            orderedBefore: { priorities[$0] > priorities[$1] }) {
            result.append(Interval(start: $0, end: $1, stack: $2))
        }
        return result
    }

    func testSharedEndpointsGapsTieOrderAndExtraCuts() {
        let spans = [Span(start: 2, end: 4), Span(start: 4, end: 6),
                     Span(start: 3, end: 5), Span(start: 3, end: 5)]
        let output = sweep(spans, cuts: [1, 3, 3, 7], end: 8, priorities: [1, 1, 2, 2])
        XCTAssertEqual(output, [
            .init(start: 0, end: 1, stack: []),
            .init(start: 1, end: 2, stack: []),
            .init(start: 2, end: 3, stack: [0]),
            .init(start: 3, end: 4, stack: [2,3,0]),
            .init(start: 4, end: 5, stack: [2,3,1]),
            .init(start: 5, end: 6, stack: [1]),
            .init(start: 6, end: 7, stack: []),
            .init(start: 7, end: 8, stack: [])
        ])
        XCTAssertEqual(sweep([], cuts: [], end: 9, priorities: []),
                       [.init(start: 0, end: 9, stack: [])])
    }

    func testClippingInvalidRangesAndLargeBoundaryValues() {
        let end = Int.max
        let spans = [Span(start: -1, end: 2), Span(start: 5, end: 5),
                     Span(start: 10, end: 9), Span(start: end-1, end: end),
                     Span(start: -4, end: -2)]
        XCTAssertEqual(sweep(spans, cuts: [-1, end], end: end, priorities: [0,0,0,0,0]), [
            .init(start: 0, end: 2, stack: [0]),
            .init(start: 2, end: end-1, stack: []),
            .init(start: end-1, end: end, stack: [3])
        ])
        XCTAssertEqual(sweep([], cuts: [], end: 0, priorities: []), [])
    }

    func testDeterministicDifferentialAgainstRescan() {
        var state: UInt64 = 0x17429
        func sample(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1
            return Int((state >> 32) % UInt64(bound))
        }
        for _ in 0..<512 {
            let end = 1 + sample(100)
            let n = sample(48)
            var spans: [Span] = []
            var priorities: [Int] = []
            for _ in 0..<n {
                let start = sample(130)-15
                let length = sample(20)-2
                spans.append(Span(start: start, end: start+length))
                priorities.append(sample(8))
            }
            let cuts = (0..<sample(30)).map { _ in sample(130)-15 }
            XCTAssertEqual(sweep(spans, cuts: cuts, end: end, priorities: priorities),
                           reference(spans, cuts: cuts, end: end, priorities: priorities))
        }
    }

    func testSparseMontageDoesNotCompareInactiveLayers() {
        let count = 10_000
        let spans = (0..<count).map { Span(start: $0*2, end: $0*2+1) }
        var comparisons = 0, intervals = 0, activeCount = 0
        BoundarySweep.forEach(from: 0, to: count*2, spans: spans,
                              orderedBefore: { a, b in comparisons += 1; return a < b }) {
            start, end, active in
            intervals += 1
            activeCount += active.count
            XCTAssertEqual(end-start, 1)
        }
        XCTAssertEqual(intervals, 20_000)
        XCTAssertEqual(activeCount, 10_000)
        XCTAssertEqual(comparisons, 0)
    }

    func testCallbackFailurePropagatesWithoutVisitingLaterIntervals() {
        enum Stop: Error { case requested }
        var intervals = 0
        XCTAssertThrowsError(try BoundarySweep.forEach(from: 0, to: 5,
            spans: [Span(start: 1, end: 2)], orderedBefore: <) { _, _, _ in
            intervals += 1
            throw Stop.requested
        })
        XCTAssertEqual(intervals, 1)
    }
}
