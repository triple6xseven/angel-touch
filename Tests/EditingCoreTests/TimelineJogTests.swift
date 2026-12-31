// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class TimelineJogTests: XCTestCase {
    func testMultipleInputsWaitThenUseTheActualSettledTickOnce() {
        var jog = TimelineJog()
        jog.enqueue(1)
        XCTAssertNil(jog.drain(from: 40, duration: 1_000, pending: true))
        jog.enqueue(5)
        jog.enqueue(-1)
        XCTAssertNil(jog.drain(from: 60, duration: 1_000, pending: true))
        XCTAssertEqual(jog.steps, 5)
        XCTAssertEqual(jog.drain(from: 100, duration: 1_000, pending: false), 200)
        XCTAssertFalse(jog.hasInput)
        XCTAssertNil(jog.drain(from: 200, duration: 1_000, pending: false))
    }

    func testOpposingInputsAndScopeChangeCannotReplayOldWork() {
        var jog = TimelineJog()
        jog.enqueue(-5)
        jog.enqueue(5)
        XCTAssertNil(jog.drain(from: 37, duration: 80, pending: false))
        jog.enqueue(4)
        XCTAssertNil(jog.drain(from: 60, duration: 100, pending: true))
        jog.reset()
        XCTAssertNil(jog.drain(from: 0, duration: 100, pending: false))
    }

    func testGridAndEdgesAgreeWithSingleStepForEveryDirection() {
        for tick: Int64 in [0, 1, 19, 20, 21, 100, 103] {
            for count: Int in [-5, -2, -1, 1, 2, 5] {
                var jog = TimelineJog()
                jog.enqueue(count)
                var expected = tick
                for _ in 0..<abs(count) {
                    expected = TimelineNavigationPlan.step(from: expected, forward: count > 0, duration: 103)
                }
                XCTAssertEqual(jog.drain(from: tick, duration: 103, pending: false), expected == tick ? nil : expected)
            }
        }
    }

    func testNoOverflowOrNegativeDurations() {
        var jog = TimelineJog()
        jog.enqueue(.max)
        jog.enqueue(.max)
        XCTAssertEqual(jog.drain(from: .max - 1, duration: .max, pending: false), Int64.max)
        jog.enqueue(.min)
        jog.enqueue(.min)
        XCTAssertEqual(jog.drain(from: .max, duration: .max, pending: false), 0)
        jog.enqueue(1)
        XCTAssertNil(jog.drain(from: .min, duration: -1, pending: false))
        XCTAssertFalse(jog.hasInput)
    }

    func testTouchAndTrackpadKeepFractionalTravelAndFilterNoise() {
        var motion = TimelineJog.Motion()
        XCTAssertNil(motion.consume(dx: 4, dy: 80, source: .drag, mode: .normal))
        XCTAssertNil(motion.consume(dx: 0, dy: 0, source: .drag, mode: .normal))
        XCTAssertEqual(motion.consume(dx: 12, dy: 0, source: .drag, mode: .normal), .step(2))
        motion.reset()
        XCTAssertNil(motion.consume(dx: 1, dy: -7, source: .continuous, mode: .normal))
        XCTAssertEqual(motion.consume(dx: 1, dy: -5, source: .continuous, mode: .normal), .step(1))
        XCTAssertEqual(motion.consume(dx: 30, dy: 12, source: .continuous, mode: .normal), .step(-1))
        motion.reset()
        XCTAssertEqual(motion.consume(dx: -24, dy: 8, source: .continuous, mode: .fast), .step(-10))
    }

    func testDiscreteWheelDoesNotScaleByDeviceSpeedOrFireOnAnEmptyEvent() {
        var motion = TimelineJog.Motion()
        XCTAssertEqual(motion.consume(dx: 0, dy: -120, source: .discrete, mode: .normal), .step(1))
        XCTAssertNil(motion.consume(dx: 0, dy: 0, source: .discrete, mode: .normal))
        XCTAssertEqual(motion.consume(dx: 0, dy: 1, source: .discrete, mode: .fast), .step(-5))
        XCTAssertEqual(motion.consume(dx: 1, dy: 0, source: .discrete, mode: .zoom), .zoom(true))
        XCTAssertNil(motion.consume(dx: .nan, dy: 0, source: .drag, mode: .normal))
        XCTAssertNil(motion.consume(dx: .infinity, dy: 0, source: .continuous, mode: .zoom))
    }

    func testChangingModifiersCannotTransferTravelToAnotherAction() {
        var motion = TimelineJog.Motion()
        XCTAssertNil(motion.consume(dx: 11, dy: 0, source: .continuous, mode: .normal))
        XCTAssertNil(motion.consume(dx: 2, dy: 0, source: .continuous, mode: .fast))
        XCTAssertNil(motion.consume(dx: 16, dy: 0, source: .continuous, mode: .zoom))
        XCTAssertEqual(motion.consume(dx: 16, dy: 0, source: .continuous, mode: .zoom), .zoom(true))
        XCTAssertEqual(motion.consume(dx: -32, dy: 0, source: .continuous, mode: .zoom), .zoom(false))
        motion.reset()
        XCTAssertNil(motion.consume(dx: 0, dy: 0, source: .continuous, mode: .zoom))
    }
}
