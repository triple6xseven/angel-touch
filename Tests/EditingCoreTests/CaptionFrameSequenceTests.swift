// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class CaptionFrameSequenceTests: XCTestCase {
    func testPartialAndWholeFrameDurations() throws {
        XCTAssertEqual(CaptionBurnPlan.frameTicks, 20)
        let cases: [(Int64, Int64)] = [(1, 1), (19, 1), (20, 1), (21, 2),
                                       (39, 2), (40, 2), (41, 3), (59, 3), (60, 3)]
        for (duration, count) in cases {
            var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: duration))
            XCTAssertEqual(sequence.frameCount, count)
            XCTAssertEqual(sequence.acceptedCount, 0)
            XCTAssertFalse(sequence.isComplete)
            for i in 0..<count {
                let tick = i * CaptionBurnPlan.frameTicks
                XCTAssertLessThan(tick, duration)
                XCTAssertTrue(sequence.accept(tick: tick))
                XCTAssertEqual(sequence.acceptedCount, i + 1)
                XCTAssertEqual(sequence.isComplete, i + 1 == count)
            }
            let complete = sequence
            XCTAssertFalse(sequence.accept(tick: count * CaptionBurnPlan.frameTicks))
            XCTAssertFalse(sequence.accept(tick: (count - 1) * CaptionBurnPlan.frameTicks))
            XCTAssertEqual(sequence, complete)
        }
    }

    func testInvalidDurationAndOverflowBounded() {
        for duration in [Int64.min, -1, 0, CaptionBurnPlan.maximumDurationTicks + 1, Int64.max] {
            XCTAssertNil(CaptionFrameSequence(durationTicks: duration))
        }
    }

    func testInvalidFramesDoNotAdvanceCursorOrComplete() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 41))
        let initial = sequence
        for bad in [Int64.min, -1, 1, 19, 20, 40, 41, Int64.max] {
            XCTAssertFalse(sequence.accept(tick: bad))
            XCTAssertEqual(sequence, initial)
        }
        XCTAssertTrue(sequence.accept(tick: 0))
        let afterFirst = sequence
        for bad in [Int64.min, -1, 0, 1, 19, 21, 40, 41, Int64.max] {
            XCTAssertFalse(sequence.accept(tick: bad))
            XCTAssertEqual(sequence, afterFirst)
        }
        XCTAssertFalse(sequence.isComplete)
        XCTAssertTrue(sequence.accept(tick: 20))
        let afterSecond = sequence
        for bad in [Int64.min, 0, 20, 21, 39, 41, 60, Int64.max] {
            XCTAssertFalse(sequence.accept(tick: bad))
            XCTAssertEqual(sequence, afterSecond)
        }
        XCTAssertFalse(sequence.isComplete)
        XCTAssertTrue(sequence.accept(tick: 40))
        XCTAssertTrue(sequence.isComplete)
        XCTAssertEqual(sequence.acceptedCount, 3)
    }

    func testMissingFinalFrameStaysIncomplete() throws {
        let durations: [Int64] = [1, 20, 21, 40, 41, CaptionBurnPlan.maximumDurationTicks]
        for duration in durations {
            var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: duration))
            for i in 0..<(sequence.frameCount - 1) {
                guard sequence.accept(tick: i * CaptionBurnPlan.frameTicks) else {
                    XCTFail("Valid prefix rejected at index \(i)")
                    return
                }
            }
            XCTAssertFalse(sequence.isComplete)
            XCTAssertEqual(sequence.acceptedCount, sequence.frameCount - 1)
            // Observing a boundary or anything later cannot fill the missing frame.
            let before = sequence
            XCTAssertFalse(sequence.accept(tick: duration))
            XCTAssertFalse(sequence.accept(tick: sequence.frameCount * CaptionBurnPlan.frameTicks))
            XCTAssertEqual(sequence, before)
        }
    }

    func testWholeHourAllFramesAndLastBoundary() throws {
        let duration = CaptionBurnPlan.maximumDurationTicks
        XCTAssertEqual(duration, 2_160_000)
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: duration))
        XCTAssertEqual(sequence.frameCount, 108_000)
        var tick: Int64 = 0
        while tick < duration {
            guard sequence.accept(tick: tick) else {
                XCTFail("Rejected valid tick \(tick)")
                return
            }
            tick += CaptionBurnPlan.frameTicks
        }
        XCTAssertEqual(sequence.acceptedCount, 108_000)
        XCTAssertTrue(sequence.isComplete)
        XCTAssertFalse(sequence.accept(tick: duration))
        XCTAssertEqual(sequence.acceptedCount, 108_000)
    }

    func testExactGridMatchesIndependentEnumeration() throws {
        for duration in Int64(1)...500 {
            var reference: [Int64] = []
            var sampleTick: Int64 = 0
            while sampleTick < duration {
                reference.append(sampleTick)
                sampleTick += CaptionBurnPlan.frameTicks
            }
            var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: duration))
            XCTAssertEqual(sequence.frameCount, Int64(reference.count))
            for tick in reference {
                let before = sequence
                XCTAssertFalse(sequence.accept(tick: tick + 1))
                XCTAssertEqual(sequence, before)
                XCTAssertTrue(sequence.accept(tick: tick))
            }
            XCTAssertTrue(sequence.isComplete)
        }
    }
}
