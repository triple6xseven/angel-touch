// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundShelfBatchTests: XCTestCase {
    func testOrderedPartialResultsKeepCommittedCopies() throws {
        var batch = try XCTUnwrap(SoundShelfBatch(count: 5))
        XCTAssertTrue(batch.record(.added,index:0))
        XCTAssertTrue(batch.record(.duplicate,index:1))
        XCTAssertFalse(batch.record(.added,index:1))
        XCTAssertFalse(batch.record(.failed,index:3,reason:.unsupported))
        XCTAssertFalse(batch.record(.added,index:2,reason:.full))
        XCTAssertFalse(batch.record(.failed,index:2,reason:.duplicate))
        XCTAssertTrue(batch.record(.failed,index:2,reason:.unsupported))
        XCTAssertEqual(batch.failureReasons,[2:.unsupported])
        XCTAssertFalse(batch.record(.failed,index:2,reason:.full))
        XCTAssertEqual(batch.failureReasons,[2:.unsupported])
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
    func testLastItemFailureIsRetainedWithoutSourcePaths() throws {
        var batch = try XCTUnwrap(SoundShelfBatch(count:50))
        for index in 0..<49 { XCTAssertTrue(batch.record(.added,index:index)) }
        XCTAssertTrue(batch.record(.failed,index:49,reason:.tooLarge))
        XCTAssertEqual(batch.added,49)
        XCTAssertEqual(batch.failureReasons,[49:.tooLarge])
        XCTAssertEqual(SoundShelfBatch.safeFailureName("My Sound.wav"),"My Sound.wav")
        for value in ["/private/sound.wav","C:\\private\\sound.wav","..","a\u{202E}.wav"] {
            XCTAssertNil(SoundShelfBatch.safeFailureName(value))
        }
        XCTAssertEqual(SoundShelfBatch.safeFailureName(String(repeating:"a",count:200))?.count,80)
    }
}
