import Foundation
import XCTest
@testable import EditingCore

final class VelocityDraftTests: XCTestCase {
    private func plan(_ s: Int64, _ t: Int64) throws -> VelocityPlan {
        try XCTUnwrap(VelocityPlan(pieces:[XCTUnwrap(VelocityPiece(sourceTicks:s,timelineTicks:t))]))
    }
    func testSplitRetainsPlaybackUntilRateChangesAndMergeRetainsDuration() throws {
        var draft = VelocityDraft(plan:try plan(1200,1200))
        let before = draft.plan
        XCTAssertEqual(draft.split(atSourceOffset:601),601)
        XCTAssertEqual(draft.sections.count,2)
        XCTAssertEqual(draft.plan,before)
        XCTAssertTrue(draft.setRate(.double,at:0))
        XCTAssertEqual(draft.sections.map(\.sourceTicks),[601,599])
        XCTAssertEqual(draft.sections[0].timelineTicks,301)
        XCTAssertEqual(draft.timelineDuration,900)
        XCTAssertEqual(draft.sourceDuration,1200)
        XCTAssertTrue(draft.mergeWithNext(at:0))
        XCTAssertEqual(draft.timelineDuration,900)
        XCTAssertEqual(draft.sections.count,1)
        XCTAssertEqual(draft.plan.sourceDuration,1200)
    }
    func testSnapExactRateAndMinimumFrames() throws {
        var draft=VelocityDraft(plan:try plan(600,150))
        // 4×: at least 20 output ticks means at least 80 source ticks.
        XCTAssertEqual(draft.snappedSplit(atSourceOffset:1),80)
        XCTAssertEqual(draft.snappedSplit(atSourceOffset:599),520)
        XCTAssertEqual(draft.snappedSplit(atSourceOffset:302),300)
        XCTAssertEqual(draft.split(atSourceOffset:302),300)
        XCTAssertEqual(draft.sections.map(\.timelineTicks),[75,75])
        XCTAssertEqual(draft.section(atSourceOffset:300),1)
        XCTAssertEqual(draft.section(atSourceOffset:600),1)
        XCTAssertNil(draft.section(atSourceOffset:601))
        XCTAssertNil(VelocityDraft(plan:try plan(100,25)).snappedSplit(atSourceOffset:50))
    }
    func testNearestRationalOverSmallAndOddDurations() throws {
        for source in Int64(1)...500 {
            for rate in VelocityRate.allCases {
                let piece=try XCTUnwrap(rate.piece(sourceTicks:source))
                XCTAssertEqual(piece.sourceTicks,source)
                XCTAssertGreaterThanOrEqual(piece.timelineTicks,1)
                XCTAssertTrue((0.25...4).contains(Double(source)/Double(piece.timelineTicks)))
                let target=Double(source)/rate.multiplier
                XCTAssertLessThanOrEqual(abs(Double(piece.timelineTicks)-target),0.75+1e-10)
            }
        }
        XCTAssertNil(VelocityRate.quarter.piece(sourceTicks:Int64.max))
        XCTAssertNotNil(VelocityRate.normal.piece(sourceTicks:Int64.max))
        XCTAssertNil(VelocityRate.double.piece(sourceTicks:0))
    }
    func testFailedEditsNeverMutate() throws {
        var draft=VelocityDraft(plan:try plan(100,100))
        let before=draft
        XCTAssertFalse(draft.setRate(.double,at:-1))
        XCTAssertFalse(draft.mergeWithNext(at:0))
        XCTAssertNil(draft.split(atSourceOffset:50))
        XCTAssertEqual(draft,before)
    }
}
