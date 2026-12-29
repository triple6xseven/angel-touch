import Foundation
import XCTest
@testable import EditingCore

final class VelocitySmoothingTests: XCTestCase {
    private func piece(_ s: Int64, _ t: Int64) throws -> VelocityPiece {
        try XCTUnwrap(VelocityPiece(sourceTicks: s, timelineTicks: t))
    }
    func testSmoothBothDirectionsPreservesExactDurationAndReducesJump() throws {
        for first in VelocityRate.allCases {
            for second in VelocityRate.allCases where first != second {
                let left = try XCTUnwrap(first.piece(sourceTicks: 2400)), right = try XCTUnwrap(second.piece(sourceTicks: 2400))
                let result = try XCTUnwrap(VelocitySmoothing.join(left, right, maximumWindow: 1200), "\\(first)→\\(second)")
                XCTAssertEqual(result.pieces.reduce(0) { $0+$1.sourceTicks }, 4800)
                XCTAssertEqual(result.pieces.reduce(0) { $0+$1.timelineTicks }, left.timelineTicks+right.timelineTicks)
                let rates = result.pieces.map { Double($0.sourceTicks)/Double($0.timelineTicks) }
                let jumps = zip(rates,rates.dropFirst()).map { abs(log2($0.1/$0.0)) }
                XCTAssertLessThan(jumps.max() ?? 0, abs(log2(second.multiplier/first.multiplier))*0.8)
                for (a,b) in zip(rates,rates.dropFirst()) {
                    if first.multiplier < second.multiplier { XCTAssertLessThanOrEqual(a,b) }
                    else { XCTAssertGreaterThanOrEqual(a,b) }
                }
                XCTAssertTrue(result.pieces.allSatisfy { $0.sourceTicks >= 60 && $0.timelineTicks >= 20 })
            }
        }
    }

    func testDraftPreservesOtherSectionsAndExactNativeMap() throws {
        let a = try piece(600,1200), b = try piece(600,300), c = try piece(600,600)
        let plan = try XCTUnwrap(VelocityPlan(pieces:[a,b,c]))
        var draft = VelocityDraft(plan:plan)
        let result = try XCTUnwrap(draft.smoothWithNext(at:0,maximumWindow:480))
        XCTAssertEqual(result.sourceWindow,480)
        XCTAssertEqual(result.outputWindow,600)
        XCTAssertEqual(result.transitionSteps,8)
        XCTAssertEqual(draft.timelineDuration,plan.timelineDuration)
        XCTAssertEqual(draft.sourceDuration,plan.sourceDuration)
        XCTAssertEqual(draft.sections.last,c)
        let map = try XCTUnwrap(draft.plan.timeMap(sourceStart:40,timelineStart:200))
        XCTAssertEqual(map.timelineBoundary(atSourceTick:40+1200),200+1500)
        let spans = try XCTUnwrap(draft.plan.nativeSpans(sourceStart:40,timelineStart:200))
        for (a,b) in zip(spans,spans.dropFirst()) {
            XCTAssertEqual(a.sourceStart+a.sourceDuration,b.sourceStart)
            XCTAssertEqual(a.timelineStart+a.timelineDuration,b.timelineStart)
        }
        let restored = try JSONDecoder().decode(VelocityPlan.self,from:JSONEncoder().encode(draft.plan))
        XCTAssertEqual(restored,draft.plan)
    }

    func testRejectShortEqualCoprimeAndOverflowWithoutMutation() throws {
        let one = try piece(300,300), short = try piece(80,40)
        XCTAssertNil(VelocitySmoothing.join(one,one,maximumWindow:1200))
        XCTAssertNil(VelocitySmoothing.join(one,short,maximumWindow:1200))
        XCTAssertNil(VelocitySmoothing.join(one,short,maximumWindow:.max))
        let awkward = try piece(1009,997)
        XCTAssertNil(VelocitySmoothing.join(awkward,one,maximumWindow:480))
        var draft = VelocityDraft(plan:try XCTUnwrap(VelocityPlan(pieces:[one,short])))
        let before = draft
        XCTAssertNil(draft.smoothWithNext(at:0,maximumWindow:480))
        XCTAssertEqual(draft,before)
        let large = try piece(.max,.max)
        XCTAssertNil(VelocitySmoothing.join(large,large,maximumWindow:2400))
    }
}
