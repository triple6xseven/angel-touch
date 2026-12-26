// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class HighlightDraftPlannerTests: XCTestCase {
    func testGlobalBudgetNotGreedyByTopRank() {
        let scale = Int64(Project.timescale)
        // The individually highest score would block two more useful moments.
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [9, 7, 7].map { Int64($0)*scale },
                                                    scores: [0.9, 0.8, 0.8],
                                                    budgetTicks: 15*scale), [1,2])
    }

    func testTiesAndShorterThanTarget() {
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [4,4,4], scores:[0.5,0.5,0.5], budgetTicks:8), [0,1])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [3,4], scores:[0.5,0.5], budgetTicks:4), [1])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [2,3], scores:[0,0], budgetTicks:8), [0,1])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [50,3], scores:[1,0.1], budgetTicks: 4), [1])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [8], scores:[1], budgetTicks: 4), [])
    }

    func testRejectsInvalidInputs() {
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [1,2], scores:[0.1], budgetTicks: 4), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [0], scores:[0.5], budgetTicks: 4), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [1], scores:[.nan], budgetTicks: 4), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [1], scores:[1.1], budgetTicks: 4), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [1], scores:[0.1], budgetTicks: 0), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [1], scores:[1], budgetTicks: Int64.max), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: .init(repeating:1,count:65),
                                                    scores:.init(repeating:1,count:65), budgetTicks:64), [])
        XCTAssertEqual(HighlightDraftPlanner.select(durations: [Int64.max,1], scores:[1,0.5], budgetTicks:1), [1])
    }

    func testSixtyFourBitsAndExactTickBudget() {
        let d = [Int64](repeating: 600, count:64)
        var s = [Double](repeating: 0.1, count:64)
        s[63] = 1
        let actual = HighlightDraftPlanner.select(durations:d,scores:s,budgetTicks:1200)
        XCTAssertEqual(actual, [0,63])
        XCTAssertEqual(actual.reduce(Int64.zero) { $0+d[$1] },1200)
    }

    func testQuietPinReservesBudgetAndExcludesOverlap() {
        // Repetitive high-scoring driving hides a quieter reveal near the end.
        let starts = [0, 5, 10, 55, 60].map { Int64($0) * 600 }
        let durations = [5, 5, 5, 5, 5].map { Int64($0) * 600 }
        let scores = [0.9, 0.9, 0.9, 0.8, 0.0]
        XCTAssertEqual(HighlightDraftPlanner.select(durations: durations, scores: scores, budgetTicks: 9000), [0, 1, 2])
        XCTAssertEqual(HighlightDraftPlanner.selectKeeping(starts: starts, durations: durations, scores: scores,
            requiredIndex: 4, budgetTicks: 9000), [0, 1, 4])
        XCTAssertEqual(HighlightDraftPlanner.selectKeeping(starts: [0, 4, 8, 3], durations: [3, 4, 2, 5],
            scores: [0.8, 1, 0.9, 0], requiredIndex: 3, budgetTicks: 10), [0, 2, 3])
        XCTAssertEqual(HighlightDraftPlanner.selectKeeping(starts: [0, 4], durations: [4, 4],
            scores: [1, 0], requiredIndex: 1, budgetTicks: 4), [1])
    }

    func testPinRejectsInvalidOrOverBudgetWithoutTrimming() {
        XCTAssertNil(HighlightDraftPlanner.selectKeeping(starts: [0], durations: [5], scores: [0],
            requiredIndex: 0, budgetTicks: 4))
        XCTAssertNil(HighlightDraftPlanner.selectKeeping(starts: [Int64.max], durations: [1], scores: [0],
            requiredIndex: 0, budgetTicks: 4))
        XCTAssertNil(HighlightDraftPlanner.selectKeeping(starts: [0, 1, 5], durations: [3, 3, 1], scores: [1, 1, 0],
            requiredIndex: 2, budgetTicks: 7))
        XCTAssertNil(HighlightDraftPlanner.selectKeeping(starts: [0], durations: [1], scores: [0],
            requiredIndex: 1, budgetTicks: 4))
        XCTAssertEqual(HighlightDraftPlanner.selectKeeping(starts: [30], durations: [3], scores: [0],
            requiredIndex: 0, budgetTicks: 15), [0])
    }

    func testAgainstExhaustiveReference() {
        var state: UInt64 = 0xab8120
        func rand(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1
            return Int((state >> 32) % UInt64(bound))
        }
        for _ in 0..<512 {
            let count = 1+rand(10), budget = 1+rand(30)
            let lengths = (0..<count).map { _ in Int64(1+rand(15)) }
            let values = (0..<count).map { _ in rand(5) }
            let scores = values.map { Double($0)/4 }
            var best = (score: -1, length: -1, mask: UInt64.zero, indices: [Int]())
            for subset in 0..<(1<<count) {
                let picked = (0..<count).filter { (subset & (1<<$0)) != 0 }
                let ticks = picked.reduce(0) { $0+Int(lengths[$1]) }
                guard ticks <= budget else { continue }
                let value = picked.reduce(0) { $0+values[$1] }
                let mask = picked.reduce(UInt64.zero) { $0 | (UInt64(1)<<(63-$1)) }
                if value > best.score || (value == best.score && (ticks > best.length ||
                    (ticks == best.length && mask > best.mask))) {
                    best = (value,ticks,mask,picked)
                }
            }
            XCTAssertEqual(HighlightDraftPlanner.select(durations:lengths,scores:scores,budgetTicks:Int64(budget)),best.indices)
        }
    }
}
