// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionVelocityCursorTests: XCTestCase {
    func testExactDualClockAtBoundaries() throws {
        let a=try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:300))
        let b=try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:1200))
        let draft=VelocityDraft(plan:try XCTUnwrap(VelocityPlan(pieces:[a,b])))
        let offsets:[Int64]=[0,599,600,601,1200]
        let actual=offsets.compactMap{VisionVelocityCursor(draft:draft,sourceOffset:$0)}
        XCTAssertEqual(actual.map(\.outputOffset),[0,299,300,302,1500])
        XCTAssertEqual(actual.map(\.section),[0,0,1,1,1])
        XCTAssertNil(VisionVelocityCursor(draft:draft,sourceOffset:1201))
    }

    func testRateEditChangesOutputNotSource() throws {
        let a=try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:300))
        var draft=VelocityDraft(plan:try XCTUnwrap(VelocityPlan(pieces:[a])))
        let before=try XCTUnwrap(VisionVelocityCursor(draft:draft,sourceOffset:301))
        XCTAssertEqual(before.snappedSplit,300)
        XCTAssertTrue(draft.setRate(.half,at:0))
        let after=try XCTUnwrap(VisionVelocityCursor(draft:draft,sourceOffset:301))
        XCTAssertEqual(after.sourceOffset,before.sourceOffset)
        XCTAssertEqual(after.outputOffset,602)
        XCTAssertEqual(VisionVelocityCursor(draft:draft,sourceOffset:1)?.snappedSplit,60)
    }

    func testAdjustableCursorClampsWithoutOverflowOrInventedInput() {
        XCTAssertEqual(VisionVelocityCursor.nudged(0,by:-60,duration:600),0)
        XCTAssertEqual(VisionVelocityCursor.nudged(599,by:60,duration:600),600)
        XCTAssertEqual(VisionVelocityCursor.nudged(Int64.max-1,by:60,duration:Int64.max),Int64.max)
        XCTAssertEqual(VisionVelocityCursor.offset(fraction:1,duration:Int64.max),Int64.max)
        XCTAssertEqual(VisionVelocityCursor.offset(fraction:0.5,duration:600),300)
        XCTAssertNil(VisionVelocityCursor.offset(fraction:.nan,duration:600))
        XCTAssertNil(VisionVelocityCursor.nudged(601,by:1,duration:600))
    }
}
