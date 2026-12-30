// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PCMWindowTests: XCTestCase {
    func testTrimmedFirstAndLastBuffer() throws {
        let first = try XCTUnwrap(PCMWindow.clip(rawStart: -12, rawCount: 100,
            effectiveStart: -4, effectiveEnd: 88, timelineEnd: 150, previousEnd: nil))
        XCTAssertEqual(first.offset, 12); XCTAssertEqual(first.start, 0); XCTAssertEqual(first.count, 88)
        let last = try XCTUnwrap(PCMWindow.clip(rawStart: 88, rawCount: 100,
            effectiveStart: 88, effectiveEnd: 180, timelineEnd: 150, previousEnd: first.end))
        XCTAssertEqual(last.offset, 0); XCTAssertEqual(last.end, 150); XCTAssertEqual(last.count, 62)
    }

    func testNoDoubleTrimAndNoInventedGapData() throws {
        let span = try XCTUnwrap(PCMWindow.clip(rawStart: 100, rawCount: 60,
            effectiveStart: 107, effectiveEnd: 154, timelineEnd: 200, previousEnd: 80))
        XCTAssertEqual(span.offset, 7); XCTAssertEqual(span.start, 107); XCTAssertEqual(span.end, 154)
        XCTAssertNil(PCMWindow.clip(rawStart: 100, rawCount: 60,
            effectiveStart: 107, effectiveEnd: 154, timelineEnd: 200, previousEnd: 108))
        XCTAssertNil(PCMWindow.clip(rawStart: 100, rawCount: 60,
            effectiveStart: 107, effectiveEnd: 161, timelineEnd: 200, previousEnd: nil))
        XCTAssertNil(PCMWindow.clip(rawStart: Int64.max, rawCount: 60,
            effectiveStart: Int64.max, effectiveEnd: Int64.max, timelineEnd: 200, previousEnd: nil))
    }
}
