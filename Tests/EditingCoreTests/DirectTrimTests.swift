import XCTest
@testable import EditingCore

final class DirectTrimTests: XCTestCase {
    func testExtendIntoGapAndMagnetWithoutMovingNeighborOrAudio() throws {
        let media = MediaAsset(filename: "real.mov", kind: .video, durationTicks: 3000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 600)
        let next = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        let audio = Clip(assetID: media.id, sourceDurationTicks: 2400, track: 1)
        let original = Project(assets: [media], clips: [clip, next, audio])
        let plan = try XCTUnwrap(DirectTrimPlan(project: original, clipID: clip.id, edge: .trailing))
        XCTAssertEqual(plan.bounds, 601...1500)
        XCTAssertEqual(plan.resolve(proposed: 1494, pointsPerTick: 1).tick, 1500)
        XCTAssertEqual(plan.resolve(proposed: 1490, pointsPerTick: 1, held: 1500).tick, 1500)
        XCTAssertEqual(plan.resolve(proposed: 1487, pointsPerTick: 1, held: 1500).tick, 1487)
        XCTAssertEqual(plan.resolve(proposed: 1494, pointsPerTick: 1, magnet: false).tick, 1494)
        var p = original
        try p.applyDirectTrim(plan, at: 1500)
        XCTAssertEqual(p.clips[0].sourceDurationTicks, 900)
        XCTAssertEqual(p.clips[1], next)
        XCTAssertEqual(p.clips[2], audio)
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
        history.redo(); XCTAssertEqual(history.current, p)
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1400))
    }

    func testReverseAndLeadingAnchorExactlyOneTick() throws {
        let media = MediaAsset(filename: "reverse.mov", kind: .video, durationTicks: 3000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 200, sourceDurationTicks: 600,
                        timelineStartTicks: 500, reversed: true)
        var p = Project(assets: [media], clips: [clip])
        let lead = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .leading))
        try p.applyDirectTrim(lead, at: 501)
        XCTAssertEqual(p.clips[0].sourceStartTicks, 200)
        XCTAssertEqual(p.clips[0].sourceDurationTicks, 599)
        XCTAssertEqual(p.clips[0].timelineStartTicks + p.clips[0].timelineDurationTicks, 1100)
        let trail = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        try p.applyDirectTrim(trail, at: 1101)
        XCTAssertEqual(p.clips[0].sourceStartTicks, 199)
        XCTAssertEqual(p.clips[0].sourceStartTicks + p.clips[0].sourceDurationTicks, 799)
    }

    func testStaleNeighborNeverOverlapsAndIllegalRangeDoesNotMutate() throws {
        let media = MediaAsset(filename: "x.mov", kind: .video, durationTicks: 4000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 1000)
        let next = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        var p = Project(assets: [media], clips: [clip, next])
        let plan = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        let original = p
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1501))
        XCTAssertEqual(p, original)
        p.clips[1].timelineStartTicks = 1300
        let changed = p
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1200))
        XCTAssertEqual(p, changed)
    }

    func testSlowInputEventuallyMovesOneTickEvenAtFitAndHoldsNoHiddenRemainder() throws {
        let media = MediaAsset(filename: "x.mov", kind: .video, durationTicks: 9000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 4000, timelineStartTicks: 1000)
        let p = Project(assets: [media], clips: [clip])
        let plan = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        var drag = PrecisionTrimDrag(origin: plan.origin, x: 0, time: 0)
        XCTAssertEqual(drag.update(x: 0.3, time: 0.1, pointsPerTick: 0.01, plan: plan, magnet: false), 5000)
        XCTAssertEqual(drag.update(x: 0.7, time: 0.2, pointsPerTick: 0.01, plan: plan, magnet: false), 5001)
        XCTAssertTrue(drag.fine)
        XCTAssertEqual(drag.update(x: 0.7, time: 0.3, pointsPerTick: 0.01, plan: plan, magnet: false), 5001)
    }
    func testSubjectMatteAdmitsOnlyVerifiedSourceCoverage() throws {
        let media=MediaAsset(filename:"source.mov",kind:.video,durationTicks:3000)
        let matte=MediaAsset(filename:"coverage.mov",kind:.subjectMatte,durationTicks:1200)
        let spec=try XCTUnwrap(SubjectMatte(assetID:matte.id,sourceStartTicks:300,sourceDurationTicks:1200))
        let clip=Clip(assetID:media.id,sourceStartTicks:600,sourceDurationTicks:600,
                      timelineStartTicks:600,track:1,subjectMatte:spec)
        let lower=Clip(assetID:media.id,sourceDurationTicks:2400,track:0)
        let original=Project(assets:[media,matte],clips:[clip,lower])
        let leading=try XCTUnwrap(DirectTrimPlan(project:original,clipID:clip.id,edge:.leading))
        let trailing=try XCTUnwrap(DirectTrimPlan(project:original,clipID:clip.id,edge:.trailing))
        XCTAssertEqual(leading.bounds,300...1199)
        XCTAssertEqual(trailing.bounds,601...1500)
        XCTAssertEqual(leading.resolve(proposed:0,pointsPerTick:1,magnet:false).tick,300)
        XCTAssertEqual(trailing.resolve(proposed:1800,pointsPerTick:1,magnet:false).tick,1500)
        var changed=original
        XCTAssertThrowsError(try changed.applyDirectTrim(trailing,at:1501))
        XCTAssertEqual(changed,original)
        try changed.applyDirectTrim(trailing,at:1500)
        XCTAssertEqual(changed.clips[0].sourceDurationTicks,900)
        XCTAssertEqual(changed.clips[0].subjectMatte,spec)
        XCTAssertEqual(changed.clips[1],lower)
        let extendedLeading=try XCTUnwrap(DirectTrimPlan(project:changed,clipID:clip.id,edge:.leading))
        try changed.applyDirectTrim(extendedLeading,at:300)
        XCTAssertEqual(changed.clips[0].sourceStartTicks,300)
        XCTAssertEqual(changed.clips[0].sourceDurationTicks,1200)
        XCTAssertNoThrow(try changed.validate())
    }

    func testFineRulerShowsRealTimelineTicksAndLegalBoundary() {
        let coarse=TrimRulerWindow(center:600,bounds:0...1200,pointsPerTick:0.01,fine:false)
        XCTAssertEqual(coarse.strideTicks,500)
        XCTAssertEqual(coarse.marks,[nil,nil,nil,100,600,1100,nil,nil,nil])
        let fine=TrimRulerWindow(center:600,bounds:598...602,pointsPerTick:0.01,fine:true)
        XCTAssertEqual(fine.strideTicks,1)
        XCTAssertEqual(fine.marks,[nil,nil,598,599,600,601,602,nil,nil])
        XCTAssertEqual(fine.halfSpanMilliseconds,6.666666666666667,accuracy:0.00001)
        let atMax=TrimRulerWindow(center:Int64.max,bounds:(Int64.max-10)...Int64.max,pointsPerTick:0.01,fine:true)
        XCTAssertEqual(atMax.marks[4],Int64.max)
        XCTAssertNil(atMax.marks[5])
    }

    func testHalfRateRetainsExactOppositeEdgeAndLegalMagnetGrid() throws {
        let media=MediaAsset(filename:"speed.mov",kind:.video,durationTicks:4000)
        let clip=Clip(assetID:media.id,sourceStartTicks:300,sourceDurationTicks:600,timelineStartTicks:601,playbackSpeed:.half)
        let next=Clip(assetID:media.id,sourceDurationTicks:50,timelineStartTicks:2000)
        let audio=Clip(assetID:media.id,sourceDurationTicks:2500,track:1)
        let original=Project(assets:[media],clips:[clip,next,audio])
        let plan=try XCTUnwrap(DirectTrimPlan(project:original,clipID:clip.id,edge:.trailing))
        XCTAssertEqual(plan.gridStep,2)
        XCTAssertEqual(plan.bounds,603...1999)
        XCTAssertFalse(plan.magnets.contains(2000))
        XCTAssertEqual(plan.resolve(proposed:2000,pointsPerTick:1).tick,1999)
        XCTAssertEqual(plan.resolve(proposed:1800,pointsPerTick:1,magnet:false).tick,1799)
        XCTAssertNil(plan.changedClip(at:1800))
        var changed=original
        XCTAssertThrowsError(try changed.applyDirectTrim(plan,at:1800));XCTAssertEqual(changed,original)
        try changed.applyDirectTrim(plan,at:1999)
        XCTAssertEqual(changed.clips[0].sourceDurationTicks,699)
        XCTAssertEqual(changed.clips[0].timelineDurationTicks,1398)
        XCTAssertEqual(changed.clips[0].playbackSpeed,.half)
        XCTAssertEqual(changed.clips[1],next);XCTAssertEqual(changed.clips[2],audio)
        var history=try ProjectHistory(original)
        try history.edit { $0=changed };history.undo();XCTAssertEqual(history.current,original)
        history.redo();XCTAssertEqual(history.current,changed)
    }

    func testOnePieceVelocityTrimsAndExtendsWithoutChangingRationalSlope() throws {
        let media=MediaAsset(filename:"speed.mov",kind:.video,durationTicks:1200)
        let piece=try XCTUnwrap(VelocityPiece(sourceTicks:201,timelineTicks:300))
        let velocity=try XCTUnwrap(VelocityPlan(pieces:[piece]))
        let clip=Clip(assetID:media.id,sourceStartTicks:201,sourceDurationTicks:201,timelineStartTicks:501,velocityPlan:velocity)
        let next=Clip(assetID:media.id,sourceDurationTicks:67,timelineStartTicks:950)
        let original=Project(assets:[media],clips:[clip,next])
        let leading=try XCTUnwrap(DirectTrimPlan(project:original,clipID:clip.id,edge:.leading))
        XCTAssertEqual(leading.gridStep,100)
        XCTAssertEqual(leading.bounds,201...701)
        XCTAssertNil(leading.changedClip(at:550))
        let shorter=try XCTUnwrap(leading.changedClip(at:601))
        XCTAssertEqual(shorter.timelineStartTicks,601)
        XCTAssertEqual(shorter.sourceStartTicks,268);XCTAssertEqual(shorter.sourceDurationTicks,134)
        XCTAssertEqual(shorter.timelineDurationTicks,200)
        XCTAssertEqual(shorter.velocityPlan?.pieces.first?.sourceUnit,67)
        XCTAssertEqual(shorter.velocityPlan?.pieces.first?.timelineUnit,100)
        let trailing=try XCTUnwrap(DirectTrimPlan(project:original,clipID:clip.id,edge:.trailing))
        XCTAssertEqual(trailing.bounds,601...901)
        var output=original
        try output.applyDirectTrim(trailing,at:901)
        XCTAssertEqual(output.clips[0].sourceDurationTicks,268)
        XCTAssertEqual(output.clips[0].timelineDurationTicks,400)
        XCTAssertEqual(output.clips[1],next)
        XCTAssertNoThrow(try output.validate())
    }

    func testFastRateDoesNotExtendBeyondWholeSourceGroupsAndVariablePlanStaysExplicit() throws {
        let media=MediaAsset(filename:"speed.mov",kind:.video,durationTicks:101)
        let clip=Clip(assetID:media.id,sourceStartTicks:1,sourceDurationTicks:96,timelineStartTicks:0,playbackSpeed:.quadruple)
        let p=Project(assets:[media],clips:[clip])
        let plan=try XCTUnwrap(DirectTrimPlan(project:p,clipID:clip.id,edge:.trailing))
        XCTAssertEqual(plan.bounds,1...25)
        var changed=p;try changed.applyDirectTrim(plan,at:25)
        XCTAssertEqual(changed.clips[0].sourceDurationTicks,100)
        XCTAssertEqual(changed.clips[0].sourceStartTicks,1)
        let a=try XCTUnwrap(VelocityPiece(sourceTicks:30,timelineTicks:60))
        let b=try XCTUnwrap(VelocityPiece(sourceTicks:30,timelineTicks:15))
        let variable=try XCTUnwrap(VelocityPlan(pieces:[a,b]))
        let ramp=Clip(assetID:media.id,sourceDurationTicks:60,velocityPlan:variable)
        let rampProject=Project(assets:[media],clips:[ramp])
        XCTAssertNil(DirectTrimPlan(project:rampProject,clipID:ramp.id,edge:.leading))
        XCTAssertNil(DirectTrimPlan(project:rampProject,clipID:ramp.id,edge:.trailing))
    }

    func testFineRulerOnlyShowsLegalSpeedGrid() {
        let window=TrimRulerWindow(center:601,bounds:201...901,pointsPerTick:1,fine:true,gridStep:100)
        XCTAssertEqual(window.strideTicks,100)
        XCTAssertEqual(window.marks,[201,301,401,501,601,701,801,901,nil])
        let large=TrimRulerWindow(center:Int64.max,bounds:0...Int64.max,pointsPerTick:1,fine:true,gridStep:Int64.max)
        XCTAssertEqual(large.marks[4],Int64.max)
        XCTAssertNil(large.marks[0])
    }

}
