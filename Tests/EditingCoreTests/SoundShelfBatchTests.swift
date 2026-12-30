// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundShelfBatchTests: XCTestCase {
    func testOrderedPartialResultsKeepCommittedCopies() throws {
        var batch = try XCTUnwrap(SoundShelfBatch(count: 5))
        XCTAssertTrue(batch.record(.added,index:0))
        XCTAssertTrue(batch.record(.duplicate,index:1))
        XCTAssertFalse(batch.record(.added,index:1))
        XCTAssertFalse(batch.record(.failed,index:3))
        XCTAssertTrue(batch.record(.failed,index:2))
        XCTAssertEqual(batch.results,[.added,.duplicate,.failed])
        XCTAssertEqual(batch.completed,3)
        XCTAssertEqual(batch.added,1)
        XCTAssertEqual(batch.duplicates,1)
        XCTAssertEqual(batch.failures,1)
        XCTAssertEqual(batch.remaining,2)
    }
    func testBoundedAndExactCompletion() throws {
        for count in [-1,0,51,Int.max] { XCTAssertNil(SoundShelfBatch(count:count)) }
        var batch = try XCTUnwrap(SoundShelfBatch(count:50))
        for index in 0..<50 { XCTAssertTrue(batch.record(.added,index:index)) }
        XCTAssertFalse(batch.record(.added,index:50))
        XCTAssertEqual(batch.added,50)
        XCTAssertEqual(batch.remaining,0)
    }
}
