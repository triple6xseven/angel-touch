// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PacingPlannerTests: XCTestCase {
    private func sample(_ index: Int, quiet: Bool) -> HighlightSample {
        .init(time: Double(index) * 0.25 + 0.125,
              audioRMS: quiet ? 0.025 : 0.2, sceneActivity: quiet ? 0.05 : 0.3)
    }

    private func plan(_ samples: [HighlightSample], duration: Double) throws -> [HighlightSuggestion] {
        PacingPlanner.suggestions(from: try XCTUnwrap(EvidenceTape(duration: duration, samples: samples)))
    }

    func testKnownLongQuietRunPreservesBothContextEdges() throws {
        let values = (0..<16).map { sample($0, quiet: (4..<10).contains($0)) }
        let result = try plan(values, duration: 4)
        XCTAssertEqual(result.map(\.start), [0, 2.25])
        XCTAssertEqual(result.map(\.end), [1.25, 4])
        XCTAssertEqual(result.map(\.peakTime), [0.625, 3.125])
        XCTAssertTrue(result.allSatisfy { $0.evidence.isEmpty && (0...1).contains($0.score) })
        XCTAssertEqual(try plan(Array(values.reversed()), duration: 4), result)
    }

    func testNoOpShortPauseAllQuietAndNoObservedActivity() throws {
        XCTAssertTrue(try plan((0..<16).map { sample($0, quiet: (4..<8).contains($0)) }, duration: 4).isEmpty)
        XCTAssertTrue(try plan((0..<16).map { sample($0, quiet: false) }, duration: 4).isEmpty)
        XCTAssertTrue(try plan((0..<16).map { sample($0, quiet: true) }, duration: 4).isEmpty)
        XCTAssertTrue(try plan([], duration: 4).isEmpty)
        // A missing span does not prove that the rest should be removed.
        XCTAssertTrue(try plan((0..<16).filter { $0 != 5 }.map { sample($0, quiet: true) }, duration: 4).isEmpty)
    }

    func testMissingChannelsAndExplicitUnknownBreakQuietRunsExactly() throws {
        var values = (0..<28).map { sample($0, quiet: (4..<23).contains($0)) }
        // 4...9 quiet; 10 audio only => unknown; 11...15 quiet; 16 absent;
        // 17...22 quiet. A duplicate explicit unavailable observation also
        // protects bin 19, splitting the latter run below minimum length.
        values[10] = .init(time: 2.625, audioRMS: 0)
        values.remove(at: 16)
        values.append(.init(time: 4.875))
        let result = try plan(values, duration: 7)
        XCTAssertEqual(result.map(\.start), [0, 2.25, 3.75])
        XCTAssertEqual(result.map(\.end), [1.25, 3.0, 7])
        for index in [10, 16, 19] {
            let start = Double(index) * 0.25
            let end = start + 0.25
            XCTAssertTrue(result.contains { $0.start <= start && $0.end >= end })
        }
        XCTAssertEqual(try plan(Array(values.reversed()), duration: 7), result)
    }

    func testSeparateChannelsPoolWithinBinAndNoQuietDuplicateMasksActivity() throws {
        let values = (0..<16).flatMap { index -> [HighlightSample] in
            let time = Double(index) * 0.25 + 0.125
            let quiet = (4..<10).contains(index)
            return [.init(time: time - 0.06, audioRMS: quiet ? 0 : 0.5),
                    .init(time: time + 0.06, sceneActivity: quiet ? 0 : 0.5)]
        }
        XCTAssertEqual(try plan(values, duration: 4).map(\.start), [0, 2.25])
        // Break the only quiet run with one conflicting active reading.
        XCTAssertTrue(try plan(values + [.init(time: 1.625, audioRMS: 0.3)], duration: 4).isEmpty)
        // A new text event is retained even when audio and motion are quiet.
        XCTAssertTrue(try plan(values + [.init(time: 1.625, textEvidence: 0.8)], duration: 4).isEmpty)
    }

    private func longNativePattern(duration: Double = 180, quietHalfBins: Range<Int> = 10..<16) -> [HighlightSample] {
        let audio = (0..<Int(ceil(duration * 4))).map { index -> HighlightSample in
            let start = Double(index) * 0.25
            let time = (start + min(duration, start + 0.25)) * 0.5
            return .init(time: time, audioRMS: quietHalfBins.contains(index / 2) ? 0.01 : 0.3)
        }
        let motion = (0..<Int(ceil(duration * 2))).map { index -> HighlightSample in
            let start = Double(index) * 0.5
            let time = (start + min(duration, start + 0.5)) * 0.5
            return .init(time: time, sceneActivity: quietHalfBins.contains(index) ? 0.02 : 0.3)
        }
        return audio + motion
    }

    func testLongNativeTwoHertzMotionAndFourHertzAudioCanProposeCuts() throws {
        let values = longNativePattern()
        let result = try plan(values, duration: 180)
        XCTAssertEqual(result.map(\.start), [0, 7.75])
        XCTAssertEqual(result.map(\.end), [5.25, 180])
        XCTAssertEqual(try plan(Array(values.reversed()), duration: 180), result)
    }

    func testLongNativeMissingAudioQuarterMotionOrUnknownStayProtected() throws {
        let values = longNativePattern()
        let missingQuarter = values.filter { $0.time != 6.625 || $0.audioRMS == nil }
            + [.init(time: 6.875, audioRMS: 0.01)] // duplicate cannot supply the missing quarter
        let result = try plan(missingQuarter, duration: 180)
        XCTAssertEqual(result.map(\.start), [0, 6.25])
        XCTAssertEqual(result.map(\.end), [5.25, 180])
        XCTAssertTrue(result.contains { $0.start <= 6.5 && $0.end >= 7 })
        let missingMotion = values.filter { $0.time != 6.75 || $0.sceneActivity == nil }
        let motionResult = try plan(missingMotion, duration: 180)
        guard result.count == 2, motionResult.count == 2 else {
            XCTFail("Both incomplete coverage cases must retain exactly two windows.")
            return
        }
        // Missing either channel protects exactly the same interval. The
        // score reflects actual known activity, so observed .02 motion vs
        // observed .01 audio in the 6.5–7.0s bin must differ by its weighted
        // contribution, not magically become equal.
        XCTAssertEqual(motionResult.map(\.start), result.map(\.start))
        XCTAssertEqual(motionResult.map(\.end), result.map(\.end))
        XCTAssertEqual(motionResult.map(\.peakTime), result.map(\.peakTime))
        XCTAssertEqual(motionResult.map(\.evidence), result.map(\.evidence))
        XCTAssertEqual(motionResult[0].score, result[0].score)
        let expectedDifference = 0.5 * (0.02 - 0.01) / (180.0 - 6.25)
        XCTAssertEqual(result[1].score - motionResult[1].score, expectedDifference, accuracy: 1e-12)
        // Missing motion or audio coverage both break the run; an explicit
        // unavailable row in its remaining earlier run prevents even that cut.
        XCTAssertTrue(try plan(missingQuarter + [.init(time: 5.75)], duration: 180).isEmpty)
    }

    func testLongPartialFinalHalfSecondNeedsOnlyPresentAudioQuarters() throws {
        let oneQuarter = longNativePattern(duration: 121.25, quietHalfBins: 240..<243)
        let result = try plan(oneQuarter, duration: 121.25)
        XCTAssertEqual(result.map(\.start), [0, 121])
        XCTAssertEqual(result.map(\.end), [120.25, 121.25])
        // A final bin that extends past .25s needs both audio observations.
        let longer = longNativePattern(duration: 121.375, quietHalfBins: 240..<243)
        XCTAssertEqual(try plan(longer, duration: 121.375).map(\.start), [0, 121.125])
        let missingLast = longer.filter { !($0.time >= 121.25 && $0.audioRMS != nil) }
        XCTAssertTrue(try plan(missingLast, duration: 121.375).isEmpty)
    }

    func testWindowCapMergesRemovalGapsWithoutDroppingActiveContent() throws {
        let duration = 900.0
        let values = (0..<3600).map { sample($0, quiet: !$0.isMultiple(of: 8)) }
        let result = try plan(values, duration: duration)
        XCTAssertEqual(result.count, 64)
        XCTAssertEqual(result.first?.start, 0)
        XCTAssertEqual(result.last?.end, duration)
        XCTAssertTrue(result.allSatisfy { $0.end > $0.start && $0.peakTime > $0.start && $0.peakTime < $0.end })
        for (one, next) in zip(result, result.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.start - one.end, 0.75)
        }
        // Every original active bin stays completely inside a retained window,
        // including the hundreds of windows that would exceed the output cap.
        for index in stride(from: 0, to: 3600, by: 8) {
            let left = Double(index) * 0.25
            XCTAssertTrue(result.contains { $0.start <= left && $0.end >= left + 0.5 })
        }
        XCTAssertEqual(try plan(Array(values.reversed()), duration: duration), result)
    }

    func testPartialLastBinAndLeadingQuietStayInsideSource() throws {
        let duration = 3.3
        let values = (0..<13).map { sample($0, quiet: $0 < 5 || $0 > 6) }
            + [.init(time: 3.275, audioRMS: 0, sceneActivity: 0)]
        let result = try plan(values, duration: duration)
        XCTAssertEqual(result.first?.start, 0)
        XCTAssertEqual(result.last?.end, duration)
        XCTAssertEqual(result.map(\.start), [0, 1, 3.05])
        XCTAssertEqual(result.map(\.end), [0.25, 2, 3.3])
    }
}
