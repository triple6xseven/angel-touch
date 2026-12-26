// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class HighlightRankerTests: XCTestCase {
    private func floor(_ count: Int = 80) -> [HighlightSample] {
        (0..<count).map { .init(time: Double($0) * 0.5, audioRMS: 0.10, sceneActivity: 0.12) }
    }
    func testSilenceAndContinuousGameplayDoNotSuggestCuts() {
        XCTAssertTrue(HighlightRanker.suggestions(from: floor(), duration: 40).isEmpty)
        let loud = (0..<80).map { HighlightSample(time: Double($0) * 0.5, audioRMS: 0.8, sceneActivity: 0.85, textEvidence: 1) }
        XCTAssertTrue(HighlightRanker.suggestions(from: loud, duration: 40).isEmpty)
    }
    func testApplauseAloneAndDistantVisualFlashDoNotCorroborate() {
        let samples = floor() + [.init(time: 10, audioRMS: 0.95), .init(time: 12, sceneActivity: 0.95)]
        XCTAssertTrue(HighlightRanker.suggestions(from: samples, duration: 40).isEmpty)
    }
    func testNearbyCuesAndOverlappingPeaksMergeButDistantEventsSurvive() {
        let samples = floor() + [.init(time: 10, audioRMS: 0.9),
            .init(time: 10.5, sceneActivity: 0.9), .init(time: 11, audioRMS: 1, sceneActivity: 1, textEvidence: 1),
            .init(time: 30, audioRMS: 1, sceneActivity: 1)]
        let found = HighlightRanker.suggestions(from: samples, duration: 40)
        XCTAssertEqual(found.count, 2)
        guard found.count == 2 else { return }
        XCTAssertEqual(found.map(\.peakTime), [11, 30])
        XCTAssertEqual(found[0].start, 8)
        XCTAssertEqual(found[0].end, 13)
        XCTAssertEqual(found[0].evidence, [.audio, .motion, .eventText])
        XCTAssertGreaterThan(found[0].score, found[1].score)
        XCTAssertEqual(HighlightRanker.suggestions(from: Array(samples.reversed()), duration: 40), found)
        XCTAssertEqual(HighlightRanker.suggestions(from: samples, duration: 40, limit: 1), [found[0]])
    }
    func testNearbySeparateChannelSamplesActuallyCorroborate() {
        let samples = floor() + [.init(time: 10, audioRMS: 1), .init(time: 10.5, sceneActivity: 1)]
        let found = HighlightRanker.suggestions(from: samples, duration: 40)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.evidence, [.audio, .motion])
    }
    func testCutBoundsAndNegativeInputs() {
        let samples = floor() + [.init(time: 0, audioRMS: 1, sceneActivity: 1),
            .init(time: 39.5, audioRMS: 1, sceneActivity: 1),
            .init(time: .nan, audioRMS: 1, sceneActivity: 1), .init(time: -1, audioRMS: 1, sceneActivity: 1),
            .init(time: 40, audioRMS: 1, sceneActivity: 1),
            .init(time: 17, audioRMS: .infinity, sceneActivity: -1, textEvidence: 2)]
        let found = HighlightRanker.suggestions(from: samples, duration: 40)
        XCTAssertEqual(found.count, 2)
        XCTAssertEqual(found.first?.start, 0)
        XCTAssertEqual(found.last?.end, 40)
        for duration in [Double.nan, .infinity, -1, 0] {
            XCTAssertTrue(HighlightRanker.suggestions(from: samples, duration: duration).isEmpty)
        }
        XCTAssertTrue(HighlightRanker.suggestions(from: samples, duration: 40, limit: 0).isEmpty)
    }
}
