// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PrivacyTrackingPlanTests:XCTestCase {
    func testMiddleAnchorProducesTwoOrderedDirectionsAndCompleteCoverage() throws {
        let p=try XCTUnwrap(PrivacyTrackingPlan(sourceStart:1000,duration:1200,anchorOffset:623))
        XCTAssertEqual(p.anchor,1623)
        XCTAssertEqual(p.backward,[1523,1423,1323,1223,1123,1023,1000])
        XCTAssertEqual(p.forward,[1723,1823,1923,2023,2123,2199])
        XCTAssertTrue(p.permitsRepeatedFrame(at:1000,backwards:true))
        XCTAssertTrue(p.permitsRepeatedFrame(at:2199,backwards:false))
        XCTAssertFalse(p.permitsRepeatedFrame(at:1023,backwards:true))
        XCTAssertFalse(p.permitsRepeatedFrame(at:1723,backwards:false))
        let sorted=Array(p.backward.reversed())+[p.anchor]+p.forward+[p.end]
        XCTAssertEqual(sorted.first,p.start);XCTAssertEqual(sorted.last,p.end)
        XCTAssertTrue(zip(sorted,sorted.dropFirst()).allSatisfy{ $0.1>$0.0 && $0.1-$0.0<=PrivacyMask.maximumGapTicks })
    }

    func testBoundariesAndOverflow() throws {
        for d in [Int64(120),121,600,18000] {
            for a in [0,1,d/2,d-2,d-1] {
                let p=try XCTUnwrap(PrivacyTrackingPlan(sourceStart:37,duration:d,anchorOffset:a))
                let ticks=Array(p.backward.reversed())+[p.anchor]+p.forward+[p.end]
                XCTAssertEqual(ticks.first,37);XCTAssertEqual(ticks.last,37+d)
                XCTAssertEqual(Set(ticks).count,ticks.count)
                XCTAssertLessThanOrEqual(ticks.count,PrivacyMask.maximumSamples)
                XCTAssertTrue(zip(ticks,ticks.dropFirst()).allSatisfy{ $0.1>$0.0 && $0.1-$0.0<=PrivacyMask.maximumGapTicks })
            }
        }
        for d in [-1,0,119,18001,Int64.max] {
            XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:d,anchorOffset:0))
        }
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:-1,duration:120,anchorOffset:0))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:Int64.max-10,duration:120,anchorOffset:0))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:120,anchorOffset:-1))
        XCTAssertNil(PrivacyTrackingPlan(sourceStart:0,duration:120,anchorOffset:120))
    }
}
