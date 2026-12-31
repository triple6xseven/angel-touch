// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class AudioSyncReviewTests:XCTestCase {
    private func context() -> AudioSyncReview.Context {
        .init(projectKey:"draft",sequenceID:UUID(),workspaceEpoch:UUID(),revision:UUID(),requestID:UUID())
    }
    private func fixture(candidateStart:Int64=7000,referenceStart:Int64=3000) -> (Project,Clip,Clip) {
        let a=MediaAsset(filename:"camera.mov",kind:.video,durationTicks:24000)
        let b=MediaAsset(filename:"microphone.wav",kind:.audio,durationTicks:24000)
        let r=Clip(assetID:a.id,sourceStartTicks:600,sourceDurationTicks:18000,timelineStartTicks:referenceStart)
        let c=Clip(assetID:b.id,sourceStartTicks:1000,sourceDurationTicks:18000,timelineStartTicks:candidateStart,track:1)
        return (.init(assets:[a,b],clips:[r,c]),r,c)
    }
    private func selection(_ p:Project,_ r:Clip,_ c:Clip,_ scope:AudioSyncReview.Context) throws -> AudioSyncReview {
        try .init(project:p,context:scope,referenceID:r.id,referenceRange:1200..<15600,
                  candidateID:c.id,candidateRange:1440..<15840)
    }
    private func proof(_ review:AudioSyncReview,lag:Int=17) throws -> AudioSyncSuggestion.Proposal {
        var state:UInt32=73423
        let a=(0..<1200).map { _ -> Double in
            state=1664525 &* state &+ 1013904223; return 0.1+0.65*Double(state)/4294967296
        }
        let b=a.indices.map { i in a.indices.contains(i-lag) ? a[i-lag] : a[(i+411)%a.count] }
        func scan(_ source:AudioSyncReview.Selection,_ bins:[Double]) throws -> AudioSyncScan {
            try .init(assetID:source.asset.id,sourceStartTicks:source.startTicks,durationTicks:source.durationTicks,
                observations:bins.enumerated().map { .init(time:(Double($0.offset)*12+6)/600,audioRMS:$0.element) })
        }
        let result=try AudioSyncSuggestion.analyze(reference:scan(review.reference,a),candidate:scan(review.candidate,b))
        guard case let .proposal(proposal)=result else { throw AudioSyncReview.Issue.mismatchedEvidence }
        return proposal
    }

    func testExactTrimPlacementAndNoMutation() throws {
        let (p,r,c)=fixture(),scope=context()
        let review=try selection(p,r,c,scope),evidence=try proof(review)
        let placement=try review.placement(evidence,project:p,context:scope)
        XCTAssertEqual(evidence.lagBins,17)
        XCTAssertEqual(evidence.candidateRangeStartOffsetTicks,-204)
        // ref source scan is 600 ticks after its trim; candidate scan is
        // 440 ticks after its own trim. Both offsets must participate.
        XCTAssertEqual(placement.proposedTimelineStart,2956)
        XCTAssertEqual(placement.movementTicks,-4044)
        XCTAssertEqual(placement.oldTimelineStart,7000)
        XCTAssertEqual(p.clips,[r,c])
        let (aligned,ar,ac)=fixture(candidateStart:2956)
        let noOp=try selection(aligned,ar,ac,scope)
        XCTAssertTrue(try noOp.placement(proof(noOp),project:aligned,context:scope).isAlreadyAligned)
    }

    func testReopenRequestRevisionSequenceAndGraphRejectStaleEvidence() throws {
        let (p,r,c)=fixture(),s=context(),review=try selection(p,r,c,s)
        let e=try proof(review)
        let stale:[AudioSyncReview.Context]=[
            .init(projectKey:s.projectKey,sequenceID:s.sequenceID,workspaceEpoch:UUID(),revision:s.revision,requestID:s.requestID),
            .init(projectKey:s.projectKey,sequenceID:s.sequenceID,workspaceEpoch:s.workspaceEpoch,revision:s.revision,requestID:UUID()),
            .init(projectKey:s.projectKey,sequenceID:s.sequenceID,workspaceEpoch:s.workspaceEpoch,revision:UUID(),requestID:s.requestID),
            .init(projectKey:s.projectKey,sequenceID:UUID(),workspaceEpoch:s.workspaceEpoch,revision:s.revision,requestID:s.requestID),
            .init(projectKey:"other",sequenceID:s.sequenceID,workspaceEpoch:s.workspaceEpoch,revision:s.revision,requestID:s.requestID)]
        for next in stale {
            XCTAssertThrowsError(try review.placement(e,project:p,context:next)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.staleReview) }
        }
        var shifted=p;shifted.clips[0].timelineStartTicks += 20
        XCTAssertThrowsError(try review.placement(e,project:shifted,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.staleReview) }
        let other=try AudioSyncReview(project:p,context:s,referenceID:r.id,referenceRange:1212..<15612,candidateID:c.id,candidateRange:1440..<15840)
        XCTAssertThrowsError(try other.placement(e,project:p,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.mismatchedEvidence) }
    }

    func testAdjacentLaneAndNegativePlacement() throws {
        let (base,r,c)=fixture(),s=context()
        for duration in [Int64(2956),2957] {
            var p=base;p.clips.append(.init(assetID:c.assetID,sourceDurationTicks:duration,track:1))
            try p.validate()
            let review=try selection(p,r,c,s),e=try proof(review)
            if duration==2956 { XCTAssertEqual(try review.placement(e,project:p,context:s).proposedTimelineStart,2956) }
            else { XCTAssertThrowsError(try review.placement(e,project:p,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.laneCollision) } }
        }
        let (p,nr,nc)=fixture(referenceStart:0)
        let review=try selection(p,nr,nc,s)
        XCTAssertThrowsError(try review.placement(proof(review),project:p,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.negativePlacement) }
    }

    func testRetimedAndSourceRangeAdmission() throws {
        let (base,r,c)=fixture(),s=context()
        var p=base;p.clips[1].playbackSpeed = .double
        try p.validate()
        XCTAssertThrowsError(try selection(p,r,c,s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.unsupportedClip) }
        p=base;p.clips[1].velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[
            try XCTUnwrap(VelocityPiece(sourceTicks:6000,timelineTicks:3000)),
            try XCTUnwrap(VelocityPiece(sourceTicks:12000,timelineTicks:15000))]))
        try p.validate()
        XCTAssertThrowsError(try selection(p,r,c,s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.unsupportedClip) }
        p=base;p.clips[1].reversed=true
        XCTAssertThrowsError(try selection(p,r,c,s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.unsupportedClip) }
        p=base;p.clips[1].assetID=r.assetID
        XCTAssertThrowsError(try selection(p,r,c,s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.sameSource) }
        XCTAssertThrowsError(try AudioSyncReview(project:base,context:s,referenceID:r.id,referenceRange:599..<15000,candidateID:c.id,candidateRange:1440..<15840))
        XCTAssertThrowsError(try AudioSyncReview(project:base,context:s,referenceID:r.id,referenceRange:1200..<1800,candidateID:c.id,candidateRange:1440..<15840))
    }

    func testOverflowRefusesInsteadOfClamping() throws {
        let (p,r,c)=fixture(referenceStart:Int64.max-18000),s=context()
        try p.validate()
        let review=try selection(p,r,c,s)
        XCTAssertThrowsError(try review.placement(proof(review,lag:-17),project:p,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.overflow) }
    }

    func testMovingCannotBreakTransition() throws {
        let (base,r,c)=fixture(),s=context()
        var p=base;p.assets[1].kind = .video
        p.clips[0].track=1;p.clips[1].track=0
        let next=Clip(assetID:c.assetID,sourceDurationTicks:600,timelineStartTicks:25000)
        p.clips.append(next);p.transitions=[.init(fromClipID:c.id,toClipID:next.id,durationTicks:120)]
        try p.validate()
        let review=try selection(p,r,c,s)
        XCTAssertThrowsError(try review.placement(proof(review),project:p,context:s)) { XCTAssertEqual($0 as? AudioSyncReview.Issue,.transitionConflict) }
    }
}
