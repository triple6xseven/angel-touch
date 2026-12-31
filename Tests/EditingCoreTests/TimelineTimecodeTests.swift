// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class TimelineTimecodeTests: XCTestCase {
    private func position(_ input: String, _ unit: TimelineTimecode.Unit = .timecode,
                          current: Int64 = 1_217, duration: Int64 = .max) throws -> Int64 {
        try TimelineTimecode.resolve(input, unit: unit, current: current, duration: duration)
    }

    func testCompactDigitsAndDelimitedPastes() throws {
        let target: Int64 = (60 + 30) * 600 + 12 * 20
        for input in ["013012", "00:01:30:12", "1:30:12", "  13012  "] {
            XCTAssertEqual(try position(input), target)
        }
        XCTAssertEqual(try position("2:03"), 1_260)
        XCTAssertEqual(try position("7"), 140)
        XCTAssertEqual(try position("100"), 600)
        XCTAssertEqual(TimelineTimecode.format(0), "00:00:00:00")
        XCTAssertEqual(TimelineTimecode.format(599), "00:00:00:29")
        XCTAssertEqual(TimelineTimecode.format(600), "00:00:01:00")
        XCTAssertEqual(TimelineTimecode.format(target), "00:01:30:12")
        XCTAssertEqual(TimelineTimecode.format(-1), "00:00:00:00")
    }

    func testOffsetsPreserveTheSubframeAndDoNotClamp() throws {
        XCTAssertEqual(try position("+3", .frames), 1_277)
        XCTAssertEqual(try position("−3", .frames), 1_157)
        XCTAssertEqual(try position("3", .frames), 60)
        XCTAssertEqual(try position("-1:02"), 577)
        XCTAssertEqual(try position("+00:01:00:00"), 37_217)
        XCTAssertEqual(try position("1217", .ticks), 1_217)
        XCTAssertEqual(try position("-1217", .ticks), 0)
        XCTAssertEqual(try position("+1", .ticks, duration: 1_218), 1_218)
        XCTAssertThrowsError(try position("+2", .ticks, duration: 1_218))
        XCTAssertThrowsError(try position("-1218", .ticks))
        XCTAssertThrowsError(try position("0", .ticks, current: 0, duration: -1))
        XCTAssertThrowsError(try position("0", .ticks, current: -1))
        XCTAssertThrowsError(try position("0", current: 6, duration: 5))
    }

    func testLocaleAndRoundingToNearestProjectTick() throws {
        XCTAssertEqual(try position("1.500", .seconds), 900)
        XCTAssertEqual(try position("1,5", .seconds), 900)
        XCTAssertEqual(try position(".125", .seconds), 75)
        XCTAssertEqual(try position("0.001", .seconds), 1)
        XCTAssertEqual(try position("0.002", .seconds), 1)
        XCTAssertEqual(try position("0.003", .seconds), 2)
        XCTAssertEqual(try position("0.999", .seconds), 599)
        XCTAssertEqual(try position("-0,125", .seconds), 1_142)
    }

    func testMalformedAndOutOfGridFieldsFail() {
        for input in ["", "+", "−", "++1", "+-1", "--1", "3 0", "00:00:00:30", "1:60:00",
                      "00:60:00:00", "1:2:3:4:5", ":02", "1::02", "1:02:", "00;29", "0:000",
                      "foo", "10060", "00.01", "30", String(repeating: "0", count: 1000)] {
            XCTAssertThrowsError(try position(input), input)
        }
        for input in ["0,1.1", "60.", ",", "1.0001", "1e2", "NaN", "inf", "1:-1", "+ 1"] {
            XCTAssertThrowsError(try position(input, .seconds), input)
        }
        for unit in [TimelineTimecode.Unit.frames, .ticks] {
            for input in ["3.2", "4:00", "0,", "1x"] {
                XCTAssertThrowsError(try position(input, unit), input)
            }
        }
    }

    func testExactFramesAcrossClockCarriesAndShortFinalInterval() throws {
        for base: Int64 in [0, 600, 36_000, 2_160_000, 216_000_000] {
            for frame: Int64 in 0..<30 {
                let tick = base + frame * 20
                let stamp = TimelineTimecode.format(tick + 19)
                XCTAssertEqual(try position(stamp), tick)
                XCTAssertEqual(try position(stamp.filter { $0 != ":" }), tick)
            }
        }
        XCTAssertEqual(try position("0", current: 0, duration: 0), 0)
        XCTAssertEqual(try position("1", .frames, current: 0, duration: 23), 20)
        XCTAssertEqual(try position("+3", .ticks, current: 20, duration: 23), 23)
        XCTAssertThrowsError(try position("+1", .frames, current: 20, duration: 23))
    }

    func testExtremeDurationRoundTripAndOverflow() throws {
        let max = Int64.max
        for tick: Int64 in [0, 1, 599, 600, 601, 36_001, 2_160_000, 216_000_000, max] {
            XCTAssertEqual(try position(TimelineTimecode.format(tick)), tick - tick % 20)
        }
        XCTAssertEqual(try position(String(max), .ticks), max)
        XCTAssertEqual(try position("-" + String(max), .ticks, current: max), 0)
        XCTAssertThrowsError(try position("+1", .ticks, current: max))
        XCTAssertThrowsError(try position(String(max), .frames))
        XCTAssertThrowsError(try position(String(max), .seconds))
        XCTAssertThrowsError(try position(String(max) + ":00:00:00"))
        XCTAssertThrowsError(try position(String(max) + "0", .ticks))
    }
}
