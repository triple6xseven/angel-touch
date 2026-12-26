// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class HighlightRankerTests: XCTestCase {
    private func floor(_ count: Int = 80) -> [HighlightSample] {
        (0..<count).map { .init(time: Double($0) * 0.5, audioRMS: 0.10, sceneActivity: 0.12) }
    }
    func testSensitiveFallbackStillRequiresTwoIndependentChanges() {
        let steady = (0..<80).map { HighlightSample(time: Double($0) * 0.5,
                                                    audioRMS: 0.04, sceneActivity: 0.08) }
        let moderate = steady + [.init(time: 10, audioRMS: 0.10, sceneActivity: 0.20)]
        XCTAssertTrue(HighlightRanker.suggestions(from: moderate, duration: 40).isEmpty)
        let candidates = HighlightRanker.suggestions(from: moderate, duration: 40, sensitive: true)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.evidence, [.audio, .motion])
        XCTAssertTrue(HighlightRanker.suggestions(from: steady, duration: 40, sensitive: true).isEmpty)
        for pulse in [HighlightSample(time: 10, audioRMS: 0.10), HighlightSample(time: 10, sceneActivity: 0.20)] {
            XCTAssertTrue(HighlightRanker.suggestions(from: steady + [pulse], duration: 40, sensitive: true).isEmpty)
        }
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

    func testRequiredEventFiltersBeforeOverlapSuppressionAndLimit() {
        let values = floor() + [
            // Strongest general candidate, but it does not carry an event cue.
            .init(time: 10, audioRMS: 1, sceneActivity: 1),
            // Slightly lower scoring event candidate whose five-second window
            // overlaps the general candidate. A filter after NMS loses it.
            .init(time: 13, audioRMS: 0.24, textEvidence: 0.75)
        ]
        let general = HighlightRanker.suggestions(from: values, duration: 40, limit: 1)
        XCTAssertEqual(general.map(\.peakTime), [10])
        XCTAssertEqual(general.first?.evidence, [.audio, .motion])
        XCTAssertEqual(HighlightRanker.suggestions(from: values, duration: 40, limit: 1, requiredEvidence: nil), general)
        let event = HighlightRanker.suggestions(from: values, duration: 40, limit: 1, requiredEvidence: .eventText)
        XCTAssertEqual(event.map(\.peakTime), [13])
        XCTAssertEqual(event.first?.evidence, [.audio, .eventText])
        XCTAssertLessThan(event.first?.start ?? 40, general.first?.end ?? 0)
        XCTAssertGreaterThan(event.first?.end ?? 0, general.first?.start ?? 40)
        XCTAssertEqual(HighlightRanker.suggestions(from: Array(values.reversed()), duration: 40,
                                                  limit: 1, requiredEvidence: .eventText), event)
    }

    func testEqualSparseNoveltyPulsesDoNotBecomeTheirOwnBaselineInEventProfile() {
        let events: [Double] = [4, 12, 20, 28]
        let values = floor() + events.map { HighlightSample(time: $0, audioRMS: 1, textEvidence: 0.9) }
        // The general ranker's historical behavior is unchanged: a positive
        // only baseline erases equally strong text observations there.
        XCTAssertTrue(HighlightRanker.suggestions(from: values, duration: 40).isEmpty)
        let found = HighlightRanker.suggestions(from: values, duration: 40, requiredEvidence: .eventText)
        XCTAssertEqual(found.map(\.peakTime), events)
        XCTAssertTrue(found.allSatisfy { $0.evidence == [.audio, .eventText] })
        XCTAssertTrue(found.allSatisfy { (0...1).contains($0.score) })
    }

    func testEventProfileRequiresAnIndependentCueEvenForStrongNovelty() {
        let pulses = [4.0, 12, 20, 28].map { HighlightSample(time: $0, textEvidence: 1) }
        XCTAssertTrue(HighlightRanker.suggestions(from: pulses, duration: 40, requiredEvidence: .eventText).isEmpty)
        let quiet = (0..<80).map { HighlightSample(time: Double($0) * 0.5, audioRMS: 0, sceneActivity: 0) }
        XCTAssertTrue(HighlightRanker.suggestions(from: quiet + pulses, duration: 40, requiredEvidence: .eventText).isEmpty)
        let constant = (0..<80).map { HighlightSample(time: Double($0) * 0.5, audioRMS: 0.9, sceneActivity: 0.9) }
        XCTAssertTrue(HighlightRanker.suggestions(from: constant + pulses, duration: 40, requiredEvidence: .eventText).isEmpty)
        let weak = floor() + [.init(time: 10, audioRMS: 1, textEvidence: 0.2)]
        XCTAssertTrue(HighlightRanker.suggestions(from: weak, duration: 40, requiredEvidence: .eventText).isEmpty)
    }

    func testUnknownAndInvalidEventValuesCannotQualifyEvenWithStrongOtherCues() {
        let values = floor() + [.init(time: 10, audioRMS: 1, sceneActivity: 1),
                                .init(time: 10, textEvidence: .nan),
                                .init(time: 10.25, textEvidence: -0.01),
                                .init(time: 10.5, textEvidence: 1.01),
                                .init(time: 9.75, textEvidence: .infinity),
                                .init(time: 10.5),
                                .init(time: .nan, textEvidence: 1),
                                .init(time: -1, textEvidence: 1),
                                .init(time: 40, textEvidence: 1)]
        XCTAssertEqual(HighlightRanker.suggestions(from: values, duration: 40).first?.evidence, [.audio, .motion])
        XCTAssertTrue(HighlightRanker.suggestions(from: values, duration: 40, requiredEvidence: .eventText).isEmpty)
    }

    func testLateAlignedEventAndMotionQualifyButDistantEventDoesNot() {
        let values = floor() + [.init(time: 10, sceneActivity: 1), .init(time: 10.5, textEvidence: 0.9)]
        let result = HighlightRanker.suggestions(from: values, duration: 40, requiredEvidence: .eventText)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.evidence, [.motion, .eventText])
        XCTAssertTrue((result.first?.start ?? 40) <= 10 && (result.first?.end ?? 0) > 10.5)
        let distant = floor() + [.init(time: 10, sceneActivity: 1), .init(time: 11, textEvidence: 0.9)]
        XCTAssertTrue(HighlightRanker.suggestions(from: distant, duration: 40, requiredEvidence: .eventText).isEmpty)
    }

}
