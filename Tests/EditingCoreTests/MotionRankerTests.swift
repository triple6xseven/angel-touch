import XCTest
@testable import EditingCore

final class MotionRankerTests: XCTestCase {
    private func signal(_ duration: Int, motion: (Double) -> Double?) -> [HighlightSample] {
        (0..<(duration * 4)).map { i in
            let time = (Double(i) + 0.5) / 4
            return HighlightSample(time: time, sceneActivity: motion(time))
        }
    }

    func testSilentSustainedMovementIsSelectedButNotDeclaredACombinedHighlight() {
        let rows = signal(30) { time in
            if (10...13).contains(time) { return 0.44 }
            if (20...23).contains(time) { return 0.29 }
            return 0.005
        }
        let found = MotionRanker.suggestions(from: rows, duration: 30)
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found[0].peakTime >= 10 && found[0].peakTime <= 13)
        XCTAssertTrue(found[1].peakTime >= 20 && found[1].peakTime <= 23)
        XCTAssertTrue(found.allSatisfy { $0.evidence == [.motion] && $0.score > 0 })
        XCTAssertTrue(HighlightRanker.suggestions(from: rows, duration: 30).isEmpty)
        XCTAssertEqual(found, MotionRanker.suggestions(from: Array(rows.reversed()), duration: 30))
    }

    func testStaticFlashRepeatedTimestampAndSparseUnknownsGiveNoCandidate() {
        XCTAssertTrue(MotionRanker.suggestions(from: signal(12) { _ in 0.018 }, duration: 12).isEmpty)
        let flash = signal(12) { time in (5...5.25).contains(time) ? 1 : 0 }
        XCTAssertTrue(MotionRanker.suggestions(from: flash, duration: 12).isEmpty)
        XCTAssertTrue(MotionRanker.suggestions(from: Array(repeating: HighlightSample(time: 1.1, sceneActivity: 1),
                                                            count: 40), duration: 10).isEmpty)
        let sparse = [HighlightSample(time: 1.1, sceneActivity: 0.9),
                      HighlightSample(time: 1.6, sceneActivity: 0.9)]
        XCTAssertTrue(MotionRanker.suggestions(from: sparse, duration: 10).isEmpty)
        let audioOnly = (0..<40).map { HighlightSample(time: Double($0) * 0.25, audioRMS: 1) }
        XCTAssertTrue(MotionRanker.suggestions(from: audioOnly, duration: 10).isEmpty)
    }

    func testContinuousMotionReturnsDistinctWholeWindowsAndBudgetedDraft() {
        let rows = signal(80) { _ in 0.18 }
        let cuts = MotionRanker.suggestions(from: rows, duration: 80)
        XCTAssertEqual(cuts.count, 16)
        for a in cuts {
            XCTAssertTrue(a.start >= 0 && a.end <= 80 && a.peakTime >= a.start && a.peakTime < a.end)
            XCTAssertTrue(a.end - a.start <= 5 && a.end - a.start >= 2)
        }
        for (i, a) in cuts.enumerated() {
            XCTAssertTrue(cuts.dropFirst(i + 1).allSatisfy { a.end <= $0.start || $0.end <= a.start })
        }
        let ticks = cuts.map { Int64(($0.end - $0.start) * Double(Project.timescale)) }
        let chosen = HighlightDraftPlanner.select(durations: ticks, scores: cuts.map(\.score),
                                                  budgetTicks: 15 * Int64(Project.timescale))
        XCTAssertEqual(chosen.count, 3)
        XCTAssertEqual(chosen.reduce(Int64.zero) { $0 + ticks[$1] }, 15 * Int64(Project.timescale))
        XCTAssertEqual(MotionRanker.suggestions(from: rows, duration: 80, limit: 1), [cuts[0]])
    }

    func testInvalidAndShortInputsFailClosed() {
        let bad = [HighlightSample(time: .nan, sceneActivity: 0.9),
                   HighlightSample(time: 1, sceneActivity: .infinity),
                   HighlightSample(time: -1, sceneActivity: 1)]
        for duration in [Double.nan, .infinity, -1, 1, 901] {
            XCTAssertTrue(MotionRanker.suggestions(from: bad, duration: duration).isEmpty)
        }
        XCTAssertTrue(MotionRanker.suggestions(from: bad, duration: 10).isEmpty)
        XCTAssertTrue(MotionRanker.suggestions(from: signal(12) { _ in 1 }, duration: 12, limit: 0).isEmpty)
    }
}
