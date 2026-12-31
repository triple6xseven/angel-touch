// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class ThumbnailSourceClockTests: XCTestCase {
    func testStillCanonicalizesOnlyAdmittedTicksAndNeverVideo() {
        for tick in [Int64(0),1,60,1799] {
            XCTAssertEqual(ThumbnailSourceClock.cacheTick(kind:.image,durationTicks:1800,requestedTick:tick),0)
            XCTAssertEqual(ThumbnailSourceClock.cacheTick(kind:.video,durationTicks:1800,requestedTick:tick),tick)
            XCTAssertNil(ThumbnailSourceClock.cacheTick(kind:.audio,durationTicks:1800,requestedTick:tick))
            XCTAssertNil(ThumbnailSourceClock.cacheTick(kind:.subjectMatte,durationTicks:1800,requestedTick:tick))
        }
        for kind in [MediaAsset.Kind.image,.video,.audio,.subjectMatte] {
            for tick in [Int64(-1),1800,Int64.max] {
                XCTAssertNil(ThumbnailSourceClock.cacheTick(kind:kind,durationTicks:1800,requestedTick:tick))
            }
            XCTAssertNil(ThumbnailSourceClock.cacheTick(kind:kind,durationTicks:0,requestedTick:0))
        }
    }

    func testRepeatedStillPositionsReduceLRUKeyMissesWithoutChangingVideo()throws {
        // Same source identity and purpose throughout. This is a key-model
        // witness, not wall-clock parse/decode performance on a phone.
        let ticks=(0..<40).map{Int64($0*60)}
        func misses(_ keys:[Int64])->Int {
            var lru:[Int64]=[],misses=0
            for key in keys {
                if let i=lru.firstIndex(of:key){lru.remove(at:i)} else {misses+=1}
                lru.insert(key,at:0)
                if lru.count>32{lru.removeLast()}
            }
            return misses
        }
        let workload=ticks+ticks
        let still=try workload.map{try XCTUnwrap(ThumbnailSourceClock.cacheTick(kind:.image,durationTicks:2400,requestedTick:$0))}
        let video=try workload.map{try XCTUnwrap(ThumbnailSourceClock.cacheTick(kind:.video,durationTicks:2400,requestedTick:$0))}
        XCTAssertEqual(misses(workload),80)
        XCTAssertEqual(misses(still),1)
        XCTAssertEqual(misses(video),80)
        XCTAssertEqual(Set(still).count,1);XCTAssertEqual(Set(video).count,40)
    }
}
