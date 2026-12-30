// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SmartReframePlanTests:XCTestCase {
    private func source(_ w:Int=1920,_ h:Int=1080,start:Int64=0,duration:Int64=1800,id:UUID=UUID())->SmartReframeSource {
        .init(assetID:id,fileIdentity:"synthetic-v1",orientation:"1,0,0,1",width:w,height:h,startTick:start,durationTicks:duration)
    }
    private func box(_ x:Double,_ y:Double,_ w:Double,_ h:Double)->UnitRegion {
        UnitRegion(x:x,y:y,width:w,height:h)!
    }
    private func face(_ x:Double,_ y:Double=0.35,_ w:Double=0.06,_ h:Double=0.24)->SmartReframeCandidate {
        .init(region:box(x,y,w,h),kind:.face,confidence:0.92)
    }
    private func row(_ tick:Int64,_ values:[SmartReframeCandidate],cut:Bool=false,insets:[SmartReframeInset]=[])->SmartReframeObservation {
        .init(pts:.init(value:tick,timescale:600),candidates:values,insets:insets,discontinuityBefore:cut)
    }
    private var portrait:EditingSize {EditingSize(width:1080,height:1920)!}

    func testNativeSeekScheduleAnchorsStartWithoutFabricatingObservation()throws {
        let durations:[Int64]=[1,2,299,300,301,599,600,601,1200,71999,72000]
        for duration in durations {
            let start:Int64=137
            let windows=try XCTUnwrap(SmartReframeSampling.windows(startTick:start,durationTicks:duration))
            XCTAssertEqual(windows.first?.requestedTick,start)
            XCTAssertEqual(windows.first?.toleranceBefore,0)
            XCTAssertEqual(windows.last?.endTick,start+duration)
            if windows.count>1 {
                XCTAssertEqual(windows.last?.requestedTick,start+duration-1)
                XCTAssertEqual(windows.last?.toleranceAfter,0)
            }
            XCTAssertLessThanOrEqual(windows.count,240)
            for w in windows {
                XCTAssertTrue((w.startTick..<w.endTick).contains(w.requestedTick))
                XCTAssertGreaterThanOrEqual(w.requestedTick-w.toleranceBefore,w.startTick)
                XCTAssertLessThan(w.requestedTick+w.toleranceAfter,w.endTick)
            }
            for (a,b) in zip(windows,windows.dropFirst()) {
                XCTAssertEqual(a.endTick,b.startTick)
                XCTAssertLessThan(b.requestedTick-a.requestedTick,SmartReframePlan.maximumGap)
            }
        }
        XCTAssertNil(SmartReframeSampling.windows(startTick:Int64.max,durationTicks:1))
        XCTAssertNil(SmartReframeSampling.windows(startTick:0,durationTicks:72001))
        let s=source(duration:1200),clip=Clip(assetID:s.assetID,sourceDurationTicks:1200)
        let anchored=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.35)]),row(450,[face(0.35)]),row(750,[face(0.35)]),row(1050,[face(0.35)])]))
        guard case .editable=anchored.graphProposal(clip:clip,canvas:portrait,currentSource:s,expectedRevision:anchored.revision) else{return XCTFail("anchored static evidence must be usable")}
        // The schedule requests zero, but a decoder may return a later
        // actual frame. The first source interval must then remain unknown.
        let late=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(20,[face(0.35)]),row(450,[face(0.35)]),row(750,[face(0.35)]),row(1050,[face(0.35)])]))
        XCTAssertEqual(late.decision(atSourceTick:0)?.reason,.unavailable)
        XCTAssertNil(late.decision(atSourceTick:19)?.crop)
        XCTAssertNotNil(late.decision(atSourceTick:20)?.crop)
        XCTAssertEqual(late.graphProposal(clip:clip,canvas:portrait,currentSource:s,expectedRevision:late.revision),.needsReview)
    }

    func testLandscapeExactGeometryAndEdgeContainment()throws {
        let s=source()
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.95,0.05,0.05,0.90)]),row(600,[face(0.95,0.05,0.05,0.90)]),row(1200,[face(0.95,0.05,0.05,0.90)])]))
        let key=try XCTUnwrap(plan.decision(atSourceTick:0)),crop=try XCTUnwrap(key.crop)
        XCTAssertEqual(crop.width,81.0/256,accuracy:1e-10)
        XCTAssertEqual(crop.height,1,accuracy:1e-10)
        XCTAssertEqual(crop.x+crop.width,1,accuracy:1e-10)
        XCTAssertTrue(SmartReframePlan.contains(crop,try XCTUnwrap(key.protectedRegion)))
        let clip=Clip(assetID:s.assetID,sourceDurationTicks:1800)
        guard case .editable(let layout,let motion)=plan.graphProposal(clip:clip,canvas:portrait,currentSource:s,expectedRevision:plan.revision) else{return XCTFail("static crop must be graph-native")}
        XCTAssertEqual(layout.primary,crop);XCTAssertNil(motion)
    }

    func testMovingTargetDeadZoneAndPanRate()throws {
        let s=source(duration:3600)
        let observations=(0..<12).map{i in row(Int64(i*300),[face(0.26+Double(i)*0.024)])}
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:observations))
        XCTAssertTrue(plan.keys.contains(where:{$0.reason == .deadZone}))
        let measured=plan.keys.filter{$0.protectedRegion != nil}
        XCTAssertEqual(measured.count,12)
        for key in measured {
            let crop=try XCTUnwrap(key.crop)
            XCTAssertTrue(SmartReframePlan.isPortrait(crop,source:s));XCTAssertTrue(SmartReframePlan.contains(crop,try XCTUnwrap(key.protectedRegion)))
        }
        for (a,b) in zip(measured,measured.dropFirst()) {
            let p=try XCTUnwrap(a.crop),q=try XCTUnwrap(b.crop)
            XCTAssertLessThanOrEqual(abs((p.x+p.width/2)-(q.x+q.width/2)),q.width*0.8*0.5+1e-8)
        }
        // All generated sample viewports stay inside the original.
        for tick in stride(from:Int64(0),to:3600,by:17) {
            if let crop=plan.decision(atSourceTick:tick)?.crop {
                XCTAssertTrue(SmartReframePlan.isPortrait(crop,source:s));XCTAssertLessThanOrEqual(crop.x+crop.width,1)
            }
        }
        // Test a small enough sweep with quantization-friendly anchor.
        let modest=try XCTUnwrap(SmartReframePlan.make(source:s,observations:(0..<12).map{i in row(Int64(i*300),[face(0.35+Double(i)*0.012)])}))
        let outcome=modest.graphProposal(clip:Clip(assetID:s.assetID,sourceDurationTicks:3600),canvas:portrait,currentSource:s,expectedRevision:modest.revision)
        if case .editable(let layout,let motion)=outcome {
            XCTAssertNil(layout.webcam)
            if let motion {XCTAssertLessThanOrEqual(motion.curve?.points.count ?? 0,16)}
        } else {
            // Unrepresentable quantized trajectory remains advisory instead of
            // claiming native render support or silently changing the canvas.
            XCTAssertEqual(outcome,.needsReview)
        }
    }

    func testTwoSubjectsAndImpossiblePanAbstain()throws {
        let s=source()
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[
            row(0,[face(0.08),face(0.84)]),row(300,[face(0.08),face(0.84)]),row(600,[face(0.2,0.2,0.5,0.5)])]))
        XCTAssertNil(plan.decision(atSourceTick:0)?.crop)
        XCTAssertEqual(plan.decision(atSourceTick:0)?.reason,.ambiguous)
        XCTAssertNil(plan.decision(atSourceTick:600)?.crop)
        let jump=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.05)]),row(60,[face(0.88)]),row(360,[face(0.88)])]))
        XCTAssertNil(jump.decision(atSourceTick:60)?.crop)
        XCTAssertNotNil(jump.decision(atSourceTick:360)?.crop)
    }

    func testDiscontinuityLossAndVerticalSource()throws {
        let s=source(duration:3000)
        let p=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[
            row(0,[face(0.19)]),row(300,[face(0.2)]),row(600,[]),row(1200,[face(0.76)],cut:true)]))
        XCTAssertNil(p.decision(atSourceTick:600)?.crop)
        XCTAssertNil(p.decision(atSourceTick:1199)?.crop)
        XCTAssertNotNil(p.decision(atSourceTick:1200)?.crop)
        XCTAssertNil(p.decision(atSourceTick:2000)?.crop)
        XCTAssertNil(p.decision(atSourceTick:3000))
        let vertical=source(1080,1920)
        let q=try XCTUnwrap(SmartReframePlan.make(source:vertical,observations:[row(0,[face(0.01,0.05,0.98,0.90)])]))
        let crop=try XCTUnwrap(q.decision(atSourceTick:0)?.crop)
        XCTAssertEqual(crop,.full)
    }

    func testVelocitySampleClockAndSplitFreezeIdentity()throws {
        let id=UUID(),s=source(start:100,duration:1800,id:id)
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(100,[face(0.30)]),row(400,[face(0.32)]),row(700,[face(0.33)]),row(1000,[face(0.38)]),row(1300,[face(0.40)]),row(1600,[face(0.42)])]))
        var clip=Clip(assetID:id,sourceStartTicks:100,sourceDurationTicks:1800,timelineStartTicks:50)
        clip.velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:1200)),try XCTUnwrap(VelocityPiece(sourceTicks:1200,timelineTicks:600))]))
        XCTAssertNil(plan.decision(clip:clip,timelineTick:49,currentSource:s))
        XCTAssertEqual(plan.decision(clip:clip,timelineTick:1250,currentSource:s),plan.decision(atSourceTick:700))
        XCTAssertEqual(plan.decision(clip:clip,timelineTick:1251,currentSource:s),plan.decision(atSourceTick:702))
        XCTAssertEqual(plan.decision(clip:clip,timelineTick:1550,currentSource:s),plan.decision(atSourceTick:1300))
        XCTAssertNil(plan.decision(clip:clip,timelineTick:1850,currentSource:s))
        var project=Project(assets:[.init(id:id,filename:"source.mov",kind:.video,durationTicks:2400)],clips:[clip])
        let tail=try project.split(clipID:clip.id,atTimelineTick:1250)
        let right=try XCTUnwrap(project.clips.first{$0.id==tail})
        XCTAssertEqual(plan.decision(clip:right,timelineTick:1250,currentSource:s),plan.decision(atSourceTick:700))
        let reopened=try JSONDecoder().decode(SmartReframePlan.self,from:JSONEncoder().encode(plan))
        XCTAssertEqual(reopened,plan)
        let freeze=Clip(assetID:UUID(),sourceDurationTicks:300,timelineStartTicks:1250)
        XCTAssertNil(reopened.decision(clip:freeze,timelineTick:1250,currentSource:s))
    }

    func testFractionalVelocityBoundaryUsesActualSample()throws {
        let s=source(duration:100)
        let p=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.2)]),row(41,[])]))
        var c=Clip(assetID:s.assetID,sourceDurationTicks:100)
        c.velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[try XCTUnwrap(VelocityPiece(sourceTicks:100,timelineTicks:50))]))
        // Source sample at T20 is 40, not the projected boundary S41.
        XCTAssertEqual(p.decision(clip:c,timelineTick:20,currentSource:s),p.decision(atSourceTick:40))
        XCTAssertEqual(p.decision(clip:c,timelineTick:21,currentSource:s),p.decision(atSourceTick:42))
        XCTAssertNotNil(p.decision(clip:c,timelineTick:20,currentSource:s)?.crop)
        XCTAssertNil(p.decision(clip:c,timelineTick:21,currentSource:s)?.crop)
        XCTAssertNil(p.decision(clip:c,timelineTick:50,currentSource:s))
    }

    func testSourceAndManualRevisionProtected()throws {
        let s=source(),p=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.3)])]))
        let c=Clip(assetID:s.assetID,sourceDurationTicks:1800)
        let changed=SmartReframeSource(assetID:s.assetID,fileIdentity:"changed",orientation:s.orientation,width:s.width,height:s.height,startTick:s.startTick,durationTicks:s.durationTicks)
        XCTAssertNil(p.decision(clip:c,timelineTick:0,currentSource:changed))
        XCTAssertNil(p.editing(tick:0,crop:nil,expectedRevision:UUID()))
        let manual=try XCTUnwrap(p.editing(tick:0,crop:nil,expectedRevision:p.revision))
        XCTAssertEqual(manual.keys.first?.reason,.manual)
        XCTAssertNil(manual.replacingAutomatic(with:p,expectedRevision:manual.revision))
        let dismissed=try XCTUnwrap(p.dismissingReaction(expectedRevision:p.revision))
        XCTAssertNil(dismissed.replacingAutomatic(with:p,expectedRevision:dismissed.revision))
        var authored=c;authored.visualLayout=ClipVisualLayout(primary:.full)
        XCTAssertEqual(p.graphProposal(clip:authored,canvas:portrait,currentSource:s,expectedRevision:p.revision),.needsReview)
        XCTAssertEqual(p.graphProposal(clip:c,canvas:EditingSize(width:1920,height:1080)!,currentSource:s,expectedRevision:p.revision),.needsReview)
    }

    func testPossibleInsetNeedsEvidenceAndManualProtectedFill()throws {
        let s=source()
        let region=box(0.70,0.05,0.25,0.28),subject=box(0.78,0.12,0.06,0.10)
        func inset(_ local:Double,_ outside:Double)->SmartReframeInset {
            .init(region:region,face:subject,rectangleConfidence:0.9,localChange:local,outsideChange:outside)
        }
        let noMotion=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300,600].map{row($0,[face(0.78)],insets:[inset(0,0.02)])}))
        XCTAssertNil(noMotion.reaction)
        let globalPan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300,600].map{row($0,[face(0.78)],insets:[inset(0.22,0.21)])}))
        XCTAssertNil(globalPan.reaction)
        let two=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300].map{row($0,[face(0.78)],insets:[inset(0.2,0.04)])}))
        XCTAssertNil(two.reaction)
        let possible=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300,600].map{row($0,[face(0.78)],insets:[inset(0.2,0.04)])}))
        XCTAssertTrue(try XCTUnwrap(possible.reaction).requiresConfirmation)
        let clip=Clip(assetID:s.assetID,sourceDurationTicks:600)
        XCTAssertNil(possible.confirmedReaction(primary:.full,secondary:region,protectedPrimary:.full,protectedSecondary:subject,canvas:portrait,cameraFraction:0.3,expectedRevision:possible.revision,clip:clip,currentSource:s))
        let primary=box(0.3,0.3,0.2,0.3)
        let confirmed=possible.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,protectedSecondary:subject,canvas:portrait,cameraFraction:0.3,expectedRevision:possible.revision,clip:clip,currentSource:s)
        XCTAssertNotNil(confirmed);XCTAssertEqual(confirmed?.webcam,region)
        let asset=MediaAsset(id:s.assetID,filename:"reaction.mp4",kind:.video,durationTicks:1800)
        let project=Project(assets:[asset],clips:[clip])
        let applied=try XCTUnwrap(possible.applyingConfirmedReaction(to:project,reviewedClip:clip,reviewedAsset:asset,
            reviewedCanvas:portrait,currentSource:s,expectedRevision:possible.revision,primary:.full,secondary:region,
            protectedPrimary:primary,protectedSecondary:subject,cameraFraction:0.3))
        XCTAssertEqual(applied.clips[0].visualLayout,confirmed)
        XCTAssertEqual(applied.assets,project.assets)
        XCTAssertNil(project.clips[0].visualLayout)
        let long=Clip(assetID:s.assetID,sourceDurationTicks:1800)
        XCTAssertNil(possible.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,protectedSecondary:subject,canvas:portrait,cameraFraction:0.3,expectedRevision:possible.revision,clip:long,currentSource:s))
        XCTAssertNotNil(possible.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,protectedSecondary:subject,canvas:portrait,cameraFraction:0.3,expectedRevision:possible.revision,clip:long,currentSource:s,allowUnobservedManualRange:true))
        var authored=clip;authored.motion=ClipMotion(preset:.pushIn,sourceStartTicks:0,sourceEndTicks:1800)
        XCTAssertNil(possible.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,protectedSecondary:subject,canvas:portrait,cameraFraction:0.3,expectedRevision:possible.revision,clip:authored,currentSource:s))
    }

    func testReactionProtectsEarlierFaceAfterActualCellFill()throws {
        let s=source()
        let region=box(0.70,0.05,0.25,0.28)
        let early=box(0.78,0.05,0.06,0.04),late=box(0.78,0.12,0.06,0.10)
        let rows=[early,late,late].enumerated().map { i,subject in
            row(Int64(i*300),[face(0.78)],insets:[.init(region:region,face:subject,
                rectangleConfidence:0.9,localChange:0.2,outsideChange:0.04)])
        }
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:rows))
        let reaction=try XCTUnwrap(plan.reaction)
        XCTAssertTrue(SmartReframePlan.contains(reaction.face,early))
        XCTAssertTrue(SmartReframePlan.contains(reaction.face,late))
        let clip=Clip(assetID:s.assetID,sourceDurationTicks:600)
        let primary=box(0.3,0.3,0.2,0.3)
        // 30% camera cell cuts the earlier face's top 0.0215 source units.
        // The last face alone would pass; the 36% cell retains both.
        XCTAssertNil(plan.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,
            protectedSecondary:late,canvas:portrait,cameraFraction:0.3,expectedRevision:plan.revision,clip:clip,currentSource:s))
        XCTAssertNotNil(plan.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,
            protectedSecondary:late,canvas:portrait,cameraFraction:0.36,expectedRevision:plan.revision,clip:clip,currentSource:s))
        XCTAssertEqual(try SmartReframePlan.decodeBounded(plan.encodeBounded()).reaction,reaction)
    }

    func testDetectorFallbackAndSimultaneousReactionFaces()throws {
        let weak=SmartReframeCandidate(region:box(0.35,0.3,0.06,0.2),kind:.face,confidence:0.59)
        let threshold=SmartReframeCandidate(region:weak.region,kind:.face,confidence:0.60)
        let person=SmartReframeCandidate(region:weak.region,kind:.person,confidence:0.82)
        XCTAssertTrue(SmartReframeDetectorPolicy.needsFallback(after:[]))
        XCTAssertTrue(SmartReframeDetectorPolicy.needsFallback(after:[weak]))
        XCTAssertFalse(SmartReframeDetectorPolicy.needsFallback(after:[threshold]))
        XCTAssertFalse(SmartReframeDetectorPolicy.needsFallback(after:[weak,person]))
        let s=source()
        let loss=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[weak])]))
        XCTAssertEqual(loss.keys[0].reason,.lost)
        let fallback=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[weak,person])]))
        XCTAssertNotNil(fallback.keys[0].crop)

        let region=box(0.72,0.60,0.20,0.30)
        let a=face(0.76,0.72,0.05,0.06),b=face(0.82,0.83,0.05,0.04)
        let outside=face(0.1,0.2,0.05,0.04)
        let envelope=try XCTUnwrap(SmartReframeDetectorPolicy.insetFaceEnvelope(in:region,candidates:[a,b,outside,weak]))
        XCTAssertEqual(envelope,SmartReframeDetectorPolicy.insetFaceEnvelope(in:region,candidates:[weak,outside,b,a]))
        XCTAssertTrue(SmartReframePlan.contains(envelope,a.region))
        XCTAssertTrue(SmartReframePlan.contains(envelope,b.region))
        XCTAssertFalse(SmartReframePlan.contains(envelope,outside.region))
        XCTAssertNil(SmartReframeDetectorPolicy.insetFaceEnvelope(in:region,candidates:[weak,outside]))
        func plan(_ f:UnitRegion)throws->SmartReframePlan {
            try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300,600].map{tick in
                row(tick,[a,b],insets:[.init(region:region,face:f,rectangleConfidence:0.9,localChange:0.2,outsideChange:0.04)])
            }))
        }
        let oldA=try plan(a.region),oldB=try plan(b.region),new=try plan(envelope)
        let clip=Clip(assetID:s.assetID,sourceDurationTicks:600),primary=box(0.4,0.3,0.15,0.3)
        func confirmed(_ p:SmartReframePlan,_ fraction:Double)->ClipVisualLayout? {
            p.confirmedReaction(primary:.full,secondary:region,protectedPrimary:primary,protectedSecondary:a.region,
                canvas:portrait,cameraFraction:fraction,expectedRevision:p.revision,clip:clip,currentSource:s)
        }
        // Earlier face-only adapter would accept one detector ordering.
        XCTAssertNotNil(confirmed(oldA,0.2))
        XCTAssertNil(confirmed(oldB,0.2))
        XCTAssertNil(confirmed(new,0.2))
        XCTAssertNotNil(confirmed(new,0.4))
    }

    func testReviewedGraphTransactionPreservesLiveProjectAndRejectsStaleTarget()throws {
        let s=source()
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[row(0,[face(0.35)]),row(600,[face(0.35)]),row(1200,[face(0.35)])]))
        let asset=MediaAsset(id:s.assetID,filename:"target.mp4",kind:.video,durationTicks:1800,captionCues:[CaptionCue(startTicks:300,durationTicks:600,text:"Witness")])
        let other=MediaAsset(filename:"other.mp4",kind:.video,durationTicks:1800)
        let audio=MediaAsset(filename:"sound.wav",kind:.audio,durationTicks:1800)
        let target=Clip(assetID:asset.id,sourceDurationTicks:1800)
        let unrelated=Clip(assetID:other.id,sourceDurationTicks:1800,timelineStartTicks:1800,visualLayout:ClipVisualLayout(primary:.full))
        let sound=Clip(assetID:audio.id,sourceDurationTicks:1800,track:1)
        let transition=ClipTransition(fromClipID:target.id,toClipID:unrelated.id,durationTicks:120)
        let live=Project(assets:[asset,other,audio],clips:[unrelated,sound,target],transitions:[transition])
        func apply(_ value:Project,_ revision:UUID?=nil)->Project? {
            plan.applyingReviewedGraph(to:value,reviewedClip:target,reviewedAsset:asset,reviewedCanvas:portrait,
                currentSource:s,expectedRevision:revision ?? plan.revision)
        }
        let edited=try XCTUnwrap(apply(live))
        XCTAssertEqual(edited.assets,live.assets);XCTAssertEqual(edited.transitions,live.transitions)
        XCTAssertEqual(edited.clips[0],unrelated);XCTAssertEqual(edited.clips[1],sound)
        XCTAssertNotNil(edited.clips[2].visualLayout)
        XCTAssertEqual(live.clips[2],target)
        var history=try ProjectHistory(live)
        try history.edit{$0=edited};history.undo();XCTAssertEqual(history.current,live)
        history.redo();XCTAssertEqual(history.current,edited)
        XCTAssertNil(apply(live,UUID()))
        var stale=live;stale.clips[2].sourceDurationTicks=1200
        XCTAssertNil(apply(stale))
        stale=live;stale.clips[2].visualLayout=ClipVisualLayout(primary:.full)
        XCTAssertNil(apply(stale))
        stale=live;stale.assets[0].filename="replaced.mp4"
        XCTAssertNil(apply(stale))
        stale=live;stale.canvasWidth=360;stale.canvasHeight=640
        XCTAssertNil(apply(stale))
        // An unrelated live edit may be preserved rather than writing back
        // the earlier scan snapshot: the original reviewed target is exact.
        var later=live;later.clips[0].visualLayout=ClipVisualLayout(primary:box(0.1,0.1,0.8,0.8))
        let laterResult=try XCTUnwrap(apply(later))
        XCTAssertEqual(laterResult.clips[0],later.clips[0])
        XCTAssertEqual(laterResult.clips[1],sound)
    }

    func testNativeGoldMotionIsRepresentableAndUndoIsAtomic()throws {
        let s=source(640,360,duration:1200)
        let rows=(0..<4).map{i->SmartReframeObservation in
            let x=0.35+0.12*Double(i*15)/59
            return row(Int64(i*300),[face(x-0.065,0.36,0.13,0.28)])
        }
        let old=try XCTUnwrap(SmartReframePlan.make(source:s,observations:rows))
        let held=try XCTUnwrap(old.decision(atSourceTick:1180))
        XCTAssertEqual(held.reason,.held)
        let oldViewport=try XCTUnwrap(held.crop)
        // The last real source picture is frame 59, not frame 45.
        // Old evidence deliberately stops early; its held crop cannot
        // certify the moving target on the unobserved terminal interval.
        let finalMarker=box(0.47+0.045-8.0/640,0.6-8.0/360,16.0/640,16.0/360)
        XCTAssertFalse(SmartReframePlan.contains(oldViewport,finalMarker))
        let terminal=row(1180,[face(0.47-0.065,0.36,0.13,0.28)])
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:rows+[terminal]))
        XCTAssertNotNil(plan.decision(atSourceTick:1180)?.protectedRegion)
        var clip=Clip(assetID:s.assetID,sourceDurationTicks:1200)
        clip.velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:300)),
            try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:1200))]))
        guard case .editable(let layout,let motion)=plan.graphProposal(clip:clip,canvas:portrait,currentSource:s,expectedRevision:plan.revision),
              let motion else{return XCTFail("native gold fixture must have a representable moving path")}
        let original=Project(assets:[.init(id:s.assetID,filename:"gold.mp4",kind:.video,durationTicks:1200)],clips:[clip],canvasWidth:1080,canvasHeight:1920)
        var history=try ProjectHistory(original)
        try history.edit { $0.clips[0].visualLayout=layout;$0.clips[0].motion=motion }
        let edited=history.current
        XCTAssertNotNil(MotionPath(clip:edited.clips[0]));XCTAssertNil(layout.webcam)
        history.undo();XCTAssertEqual(history.current,original)
        history.redo();XCTAssertEqual(history.current,edited)
        let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(edited))
        XCTAssertEqual(reopened,edited)
        var split=reopened
        _=try split.split(clipID:clip.id,atTimelineTick:300)
        // The authored 60-frame motion fixture has 75 output frames after
        // 2x / 0.5x velocity. Check all actual graph poses, including the
        // actual terminal source observation, rather than only control knots.
        var checked=0
        for tick in stride(from:Int64(0),to:1500,by:20) {
            let frameClip=try XCTUnwrap(split.clips.first{c in
                c.timeMap.map{tick >= $0.timelineStart && tick < $0.timelineEnd} ?? false
            })
            let map=try XCTUnwrap(frameClip.timeMap),st=try XCTUnwrap(map.sourceSample(atTimelineTick:tick))
            let base=try XCTUnwrap(frameClip.visualLayout?.primary),path=try XCTUnwrap(MotionPath(clip:frameClip))
            let pose=path.pose(elapsedTicks:Double(tick-map.timelineStart))
            let k=min(1080/(base.width*640),1920/(base.height*360))
            let w=1080/(k*pose.zoom*640),h=1920/(k*pose.zoom*360)
            let cx=base.x+base.width*(0.5-pose.x/pose.zoom),cy=base.y+base.height*(0.5-pose.y/pose.zoom)
            let actual=try XCTUnwrap(UnitRegion(x:cx-w/2,y:cy-h/2,width:w,height:h))
            XCTAssertTrue(SmartReframePlan.contains(base,actual,tolerance:1e-7),"exposed bars at \(tick)")
            let index=min(59,Int(st/20)),x=0.35+0.12*Double(index)/59
            for signX in [-1.0,1.0] {for signY in [-1.0,1.0] {
                let mx=x+signX*0.045,my=0.5+signY*0.10
                let marker=box(mx-8.0/640,my-8.0/360,16.0/640,16.0/360)
                XCTAssertTrue(SmartReframePlan.contains(actual,marker),"marker clipped at \(tick)")
                checked+=1
            }}
        }
        XCTAssertEqual(checked,300)
    }

    func testNativeGoldOracleMatchesQuantizedGraphAtEveryOutputFrame()throws {
        // Match the native 360x640 fixture EXACTLY: saliency confidence 1,
        // five source observations, original 60 frames, split after 2x.
        let s=source(640,360,duration:1200),canvas=EditingSize(width:360,height:640)!
        let rows=[0,15,30,45,59].map { frame in
            let x=0.35+0.12*Double(frame)/59
            return row(Int64(frame*20),[.init(region:box(x-0.065,0.36,0.13,0.28),kind:.saliency,confidence:1)])
        }
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:rows))
        var clip=Clip(assetID:s.assetID,sourceDurationTicks:1200)
        clip.velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:300)),
            try XCTUnwrap(VelocityPiece(sourceTicks:600,timelineTicks:1200))]))
        guard case .editable(let layout,let motion)=plan.graphProposal(clip:clip,canvas:canvas,currentSource:s,expectedRevision:plan.revision),let motion else{return XCTFail("native graph not representable")}
        clip.visualLayout=layout;clip.motion=motion
        var project=Project(assets:[.init(id:s.assetID,filename:"gold.mp4",kind:.video,durationTicks:1200)],clips:[clip],canvasWidth:360,canvasHeight:640)
        try project.validate();try project.split(clipID:clip.id,atTimelineTick:300)
        project=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
        let full=try XCTUnwrap(CanvasFrame(x:0,y:0,width:1,height:1))
        var checked=0,maxDelta=0.0,terminalWitnesses:[[Double]]=[]
        for tick in stride(from:Int64(0),to:1500,by:20) {
            let segment=try XCTUnwrap(project.clips.first { c in c.timeMap.map{tick >= $0.timelineStart && tick < $0.timelineEnd} ?? false })
            let map=try XCTUnwrap(segment.timeMap),st=try XCTUnwrap(map.sourceSample(atTimelineTick:tick))
            let base=try XCTUnwrap(segment.visualLayout?.primary),path=try XCTUnwrap(MotionPath(clip:segment))
            let placed=try XCTUnwrap(CompositionGeometry.place(source:base,sourceSize:EditingSize(width:640,height:360)!,destination:full,canvasSize:canvas,mode:.fit))
            let pose=path.pose(elapsedTicks:Double(tick-map.timelineStart))
            let ideal=try XCTUnwrap(plan.decision(clip:segment,timelineTick:tick,currentSource:s)?.crop)
            let fitW=360*placed.destination.width,fitH=640*placed.destination.height
            // Match native Placement (source ROI fit, then center zoom and
            // pan by fitted width/height). Transform real authored integer
            // pixel centers; the ideal oracle uses normalized centers.
            func projectPixel(_ sx:Double,_ sy:Double)->(Double,Double) {
                let x=360*placed.destination.x+(sx-placed.source.x)/placed.source.width*fitW
                let y=640*placed.destination.y+(sy-placed.source.y)/placed.source.height*fitH
                return (x*pose.zoom+(1-pose.zoom)*180+pose.x*fitW,
                        y*pose.zoom+(1-pose.zoom)*320+pose.y*fitH)
            }
            let frame=min(59,Int(st/20)),center=0.35+0.12*Double(frame)/59
            for signY in [-1.0,1.0] {for signX in [-1.0,1.0] {
                let mx=center+signX*0.045,my=0.5+signY*0.10
                let cx=Int(mx*640),cy=Int(my*360)
                let actual=projectPixel(Double(cx)/640,Double(cy)/360)
                let sampleX=Int((mx-ideal.x)/ideal.width*360),sampleY=Int((my-ideal.y)/ideal.height*640)
                maxDelta=max(maxDelta,max(abs(Double(sampleX)-actual.0),abs(Double(sampleY)-actual.1)))
                // The authored 17x17 source square has an inner 11x11 core.
                // A sample from the native ±8 neighborhood must fall inside
                // that core, not merely somewhere within the ideal viewport.
                let lo=projectPixel(Double(cx-5)/640,Double(cy-5)/360)
                let hi=projectPixel(Double(cx+5)/640,Double(cy+5)/360)
                let intersects=[-8,0,8].contains { dx in [-8,0,8].contains { dy in
                    let x=Double(sampleX+dx),y=Double(sampleY+dy)
                    return x>=0 && x<360 && y>=0 && y<640 && x>=lo.0 && x<=hi.0 && y>=lo.1 && y<=hi.1
                }}
                XCTAssertTrue(intersects,"oracle misses quantized inner marker at tick \(tick), source \(st), actual \(actual), expected \(sampleX),\(sampleY)")
                if tick==1480 {terminalWitnesses.append([Double(sampleX),Double(sampleY),actual.0,actual.1])}
                checked+=1
            }}
        }
        XCTAssertEqual(checked,300);XCTAssertEqual(terminalWitnesses.count,4)
        print("SMART_REFRAME_ORACLE_METRICS samples=\(checked) maximum_center_delta_px=\(maxDelta) terminal=\(terminalWitnesses)")
    }

    func testReviewPersistsActualEvidenceAndRejectsFutureVersion()throws {
        let s=source()
        let pts=SmartReframePTS(value:1001,timescale:30000)
        let observed=SmartReframeObservation(pts:pts,candidates:[face(0.35)])
        let plan=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[observed]))
        let data=try plan.encodeBounded()
        let reopened=try SmartReframePlan.decodeBounded(data)
        XCTAssertEqual(reopened.observations,[observed])
        XCTAssertEqual(reopened.observations.first?.pts.value,1001)
        XCTAssertEqual(reopened.observations.first?.pts.timescale,30000)
        XCTAssertEqual(reopened.source.evidenceEngine,"author-supplied-v1")
        var future=try XCTUnwrap(JSONSerialization.jsonObject(with:data) as? [String:Any])
        future["version"]=999
        XCTAssertThrowsError(try SmartReframePlan.decodeBounded(JSONSerialization.data(withJSONObject:future)))
        XCTAssertThrowsError(try SmartReframePlan.decodeBounded(Data(count:SmartReframePlan.maximumEncodedBytes+1)))
        let manual=try XCTUnwrap(reopened.editing(tick:0,crop:nil,expectedRevision:reopened.revision))
        XCTAssertEqual(manual.observations,[observed])
    }

    func testRestoredAutomaticClaimsMustMatchRetainedEvidence()throws {
        let s=source(duration:1200)
        let inset=SmartReframeInset(region:box(0.70,0.05,0.25,0.28),face:box(0.78,0.12,0.06,0.10),
            rectangleConfidence:0.9,localChange:0.2,outsideChange:0.04)
        let original=try XCTUnwrap(SmartReframePlan.make(source:s,observations:[0,300,600].map {
            row($0,[face(0.35)],insets:[inset])
        }))
        XCTAssertNotNil(original.reaction)
        let encoded=try original.encodeBounded()
        let root=try XCTUnwrap(JSONSerialization.jsonObject(with:encoded) as? [String:Any])
        let keys=try XCTUnwrap(root["keys"] as? [[String:Any]])
        XCTAssertTrue(keys.count>=3)
        XCTAssertNotNil(keys[0]["protectedRegion"])
        func reject(_ changed:[String:Any],_ message:String)throws {
            XCTAssertThrowsError(try SmartReframePlan.decodeBounded(JSONSerialization.data(withJSONObject:changed)),message)
        }
        // All three variants still have geometrically valid crops and
        // ordered keys, but they no longer describe the measured evidence.
        var missingProtection=root,withoutProtection=keys
        withoutProtection[0].removeValue(forKey:"protectedRegion")
        missingProtection["keys"]=withoutProtection
        try reject(missingProtection,"automatic key lost its measured protection")
        var mislabeled=root,changedReason=keys
        changedReason[0]["reason"]="held"
        mislabeled["keys"]=changedReason
        try reject(mislabeled,"measured key was relabeled")
        var missingKey=root
        missingKey["keys"]=Array(keys.enumerated().filter{$0.offset != 1}.map{$0.element})
        try reject(missingKey,"automatic evidence key was removed")
        var missingReaction=root
        missingReaction.removeValue(forKey:"reaction")
        try reject(missingReaction,"reaction disappeared without explicit dismissal")

        // Manual replacement at a measured tick, insertion between measured
        // ticks, and explicit dismissal are legitimate editorial choices.
        let replace=try XCTUnwrap(original.editing(tick:0,crop:nil,expectedRevision:original.revision))
        let insert=try XCTUnwrap(replace.editing(tick:150,crop:original.keys[0].crop,expectedRevision:replace.revision))
        let dismissed=try XCTUnwrap(insert.dismissingReaction(expectedRevision:insert.revision))
        XCTAssertEqual(try SmartReframePlan.decodeBounded(dismissed.encodeBounded()),dismissed)
        XCTAssertEqual(dismissed.observations,original.observations)
    }

    func testInvalidEvidenceAndBoundedWorkload()throws {
        let s=source(duration:72000)
        XCTAssertNil(SmartReframePlan.make(source:s,observations:[row(0,[]),row(0,[])]))
        XCTAssertNil(SmartReframePlan.make(source:s,observations:[row(0,[.init(region:.full,kind:.face,confidence:.nan)])]))
        XCTAssertNil(SmartReframePlan.make(source:s,observations:Array(repeating:row(0,[]),count:241)))
        let frames=(0..<240).map{row(Int64($0*300),[face(0.25+0.12*sin(Double($0)/20))])}
        let begun=DispatchTime.now().uptimeNanoseconds
        var plan:SmartReframePlan?
        for _ in 0..<20{plan=SmartReframePlan.make(source:s,observations:frames)}
        let ms=Double(DispatchTime.now().uptimeNanoseconds-begun)/1_000_000/20
        let actual=try XCTUnwrap(plan)
        XCTAssertLessThanOrEqual(actual.keys.count,SmartReframePlan.maximumKeys)
        let size=try JSONEncoder().encode(actual).count
        #if os(Linux)
        let mem=(try? String(contentsOfFile:"/proc/self/status",encoding:.utf8))?.split(separator:"\n").first{$0.hasPrefix("VmHWM:")} ?? "VmHWM unavailable"
        print("SMART_REFRAME_PORTABLE_METRICS samples=240 mean_ms=\(ms) keys=\(actual.keys.count) json_bytes=\(size) process_\(mem)")
        #else
        print("SMART_REFRAME_PORTABLE_METRICS samples=240 mean_ms=\(ms) keys=\(actual.keys.count) json_bytes=\(size)")
        #endif
    }
}
