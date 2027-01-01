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

    func testNativeTimebaseUsesOnlyNearestRepresentationOfNextFrame() throws {
        let scales: [Int32] = [30, 600, 1_000, 30_000, 1_000_000_000]
        for scale in scales {
            var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 2_161))
            for i in Int64(0)..<sequence.frameCount {
                let expected = i * 20
                // Independent quotient/remainder oracle for a native rational clock.
                let numerator = expected * Int64(scale)
                let native = (numerator + 300) / 600
                let unchanged = sequence
                XCTAssertNil(sequence.acceptNative(value: native + 1, timescale: scale))
                XCTAssertEqual(sequence, unchanged)
                if native > 0 {
                    XCTAssertNil(sequence.acceptNative(value: native - 1, timescale: scale))
                    XCTAssertEqual(sequence, unchanged)
                }
                XCTAssertEqual(sequence.acceptNative(value: native, timescale: scale), expected)
            }
            XCTAssertTrue(sequence.isComplete)
            XCTAssertNil(sequence.acceptNative(value: 0, timescale: scale))
        }
    }

    func testNativeTimebaseRejectsCoarseClockAndWrongSequence() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 41))
        let invalidScales: [Int32] = [Int32.min, -1, 0]
        for scale in invalidScales {
            XCTAssertNil(sequence.acceptNative(value: 0, timescale: scale))
        }
        // Exact observed native first-frame representation. A denominator
        // of one for 0 seconds does not imply a one-Hz sampling cadence.
        XCTAssertEqual(sequence.acceptNative(value: 0, timescale: 1), 0)
        let before = sequence
        XCTAssertNil(sequence.acceptNative(value: 0, timescale: 1_000)) // duplicate
        XCTAssertNil(sequence.acceptNative(value: 67, timescale: 1_000)) // skipped frame
        XCTAssertNil(sequence.acceptNative(value: 0, timescale: 1)) // coarse duplicate
        XCTAssertNil(sequence.acceptNative(value: 1, timescale: 29)) // coarse inexact timestamp
        XCTAssertNil(sequence.acceptNative(value: Int64.max, timescale: Int32.max))
        // 1/30 represented at 31 Hz differs by >half a 600 Hz tick.
        XCTAssertNil(sequence.acceptNative(value: 1, timescale: 31))
        XCTAssertEqual(sequence, before)
        XCTAssertEqual(sequence.acceptNative(value: 33, timescale: 1_000), 20)
        XCTAssertEqual(sequence.acceptNative(value: 2, timescale: 30), 40)
        XCTAssertTrue(sequence.isComplete)
    }

    func testNativeReducedExactRationalsAndNoCoarseRounding() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 1_201))
        // A single native stream is free to reduce each PTS independently:
        // 0/1, 1/30, 1/15, 1/10, ..., 1/1. This was the actual first-frame
        // counterexample in the native 5.6-second caption fixture.
        func gcd(_ a: Int64, _ b: Int64) -> Int64 {
            var x = a, y = b
            while y != 0 { let r = x % y; x = y; y = r }
            return x
        }
        for i in Int64(0)..<sequence.frameCount {
            let tick = i * 20
            let divisor = gcd(tick, 600)
            let value = tick / divisor, scale = Int32(600 / divisor)
            let before = sequence
            XCTAssertNil(sequence.acceptNative(value: value + 1, timescale: scale))
            XCTAssertEqual(sequence, before)
            XCTAssertEqual(sequence.acceptNative(value: value, timescale: scale), tick)
        }
        XCTAssertTrue(sequence.isComplete)
    }


    func testBoundedTerminalRecoveryForActual401Of405Failure() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 8100))
        XCTAssertEqual(sequence.frameCount,405)
        XCTAssertNil(sequence.terminalRecoveryTick)
        for i in Int64(0)..<398 { XCTAssertTrue(sequence.accept(tick:i*20)) }
        XCTAssertNil(sequence.terminalRecoveryTick) // seven missing: fail closed
        for i in Int64(398)..<401 { XCTAssertTrue(sequence.accept(tick:i*20)) }
        for i in Int64(401)..<405 {
            XCTAssertEqual(sequence.terminalRecoveryTick,i*20)
            let before=sequence
            XCTAssertFalse(sequence.accept(tick:(i+1)*20))
            XCTAssertEqual(sequence,before)
            XCTAssertTrue(sequence.accept(tick:i*20))
        }
        XCTAssertTrue(sequence.isComplete)
        XCTAssertNil(sequence.terminalRecoveryTick)
        var one=try XCTUnwrap(CaptionFrameSequence(durationTicks:1))
        XCTAssertEqual(one.terminalRecoveryTick,0)
        XCTAssertTrue(one.accept(tick:0))
        XCTAssertNil(one.terminalRecoveryTick)
        let empty=try XCTUnwrap(CaptionFrameSequence(durationTicks:120))
        XCTAssertNil(empty.terminalRecoveryTick)
    }

    func testQueuedRecoveryOfObserved41Of60RequiresExactPrefixAndBoundedWork() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 1_200))
        XCTAssertEqual(sequence.frameCount, 60)
        for i in Int64(0)..<36 { XCTAssertTrue(sequence.accept(tick: i * 20)) }
        XCTAssertEqual(sequence.queuedTerminalRecoveryTick(width: 320, height: 180), 720)
        for i in Int64(36)..<41 { XCTAssertTrue(sequence.accept(tick: i * 20)) }
        XCTAssertNil(sequence.terminalRecoveryTick) // ordinary caption cap stays six
        XCTAssertNil(sequence.queuedTerminalRecoveryTick(width: 3840, height: 2160))
        for i in Int64(41)..<60 {
            XCTAssertEqual(sequence.queuedTerminalRecoveryTick(width: 320, height: 180), i * 20)
            let before = sequence
            XCTAssertFalse(sequence.accept(tick: (i+1)*20))
            XCTAssertEqual(sequence, before)
            XCTAssertTrue(sequence.accept(tick: i*20))
        }
        XCTAssertTrue(sequence.isComplete)
        XCTAssertNil(sequence.queuedTerminalRecoveryTick(width: 320, height: 180))
        var excess = try XCTUnwrap(CaptionFrameSequence(durationTicks: 1_200))
        for i in Int64(0)..<35 { XCTAssertTrue(excess.accept(tick:i*20)) }
        XCTAssertNil(excess.queuedTerminalRecoveryTick(width: 320, height: 180))
        var sparse = try XCTUnwrap(CaptionFrameSequence(durationTicks: 600))
        for i in Int64(0)..<14 { XCTAssertTrue(sparse.accept(tick:i*20)) }
        XCTAssertNil(sparse.queuedTerminalRecoveryTick(width: 320, height: 180))
        let empty = try XCTUnwrap(CaptionFrameSequence(durationTicks: 120))
        XCTAssertNil(empty.queuedTerminalRecoveryTick(width: 320, height: 180))
        XCTAssertNil(excess.queuedTerminalRecoveryTick(width: Int.max, height: 180))
        var long = try XCTUnwrap(CaptionFrameSequence(durationTicks: 36_001))
        for i in 0..<(long.frameCount-1) { XCTAssertTrue(long.accept(tick:i*20)) }
        XCTAssertNil(long.queuedTerminalRecoveryTick(width: 320, height: 180))
    }

    func testObservedQueuedCaption41Of60AdmitsOnlyCompletedShortQueue() throws {
        var sequence = try XCTUnwrap(CaptionFrameSequence(durationTicks: 1_200))
        for i in Int64(0)..<41 { XCTAssertTrue(sequence.accept(tick: i*20)) }
        XCTAssertNil(sequence.terminalRecoveryTick)
        XCTAssertTrue(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 1_200, withinUHD: true, queued: true))
        XCTAssertFalse(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 1_200, withinUHD: true, queued: false))
        XCTAssertFalse(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 36_001, withinUHD: true, queued: true))
        XCTAssertFalse(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 1_200, withinUHD: false, queued: true))
        XCTAssertFalse(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 0, withinUHD: true, queued: true))
        XCTAssertTrue(CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: 36_000, withinUHD: true, queued: true))
        XCTAssertEqual(sequence.queuedTerminalRecoveryTick(width: 320, height: 180), 820)
    }

}
