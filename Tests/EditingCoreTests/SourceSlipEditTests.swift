// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SourceSlipEditTests: XCTestCase {
    private func fixture() throws -> (Project, Clip, Clip, Clip) {
        let picture = MediaAsset(filename: "picture.mov", kind: .video, durationTicks: 2000,
            captionCues: [.init(startTicks: 160, durationTicks: 40, text: "source cue")])
        let sound = MediaAsset(filename: "sound.wav", kind: .audio, durationTicks: 2000)
        let plan = try XCTUnwrap(VelocityPlan(pieces: [try XCTUnwrap(VelocityPiece(sourceTicks: 200, timelineTicks: 100)),
            try XCTUnwrap(VelocityPiece(sourceTicks: 400, timelineTicks: 500))]))
        let a = Clip(assetID: picture.id, sourceStartTicks: 100, sourceDurationTicks: 600, timelineStartTicks: 300, velocityPlan: plan)
        let b = Clip(assetID: picture.id, sourceStartTicks: 900, sourceDurationTicks: 300, timelineStartTicks: 900)
        let audio = Clip(assetID: sound.id, sourceDurationTicks: 1200, track: 1)
        let project = Project(assets: [picture, sound], clips: [b, audio, a],
                              transitions: [.init(fromClipID: a.id, toClipID: b.id, durationTicks: 80)])
        try project.validate()
        return (project,a,b,audio)
    }

    func testVelocitySlipKeepsCutsRatesTransitionsAndEverySourceSample() throws {
        let (original,a,b,audio) = try fixture()
        var old = original
        // Neither existing trim can express an equal-length shifted velocity window.
        XCTAssertThrowsError(try old.rippleTrim(clipID: a.id, sourceStartTicks: 160, sourceDurationTicks: 600)) {
            XCTAssertEqual($0 as? PlaybackSpeedError, .unalignedBoundary)
        }
        XCTAssertThrowsError(try old.trim(clipID: a.id, sourceStartTicks: 160, sourceDurationTicks: 600))
        XCTAssertEqual(old,original)
        let edit = try SourceSlipEdit.prepare(in: original, clipID: a.id, sourceStartTicks: 160)
        XCTAssertEqual(edit.availableStarts, 0...1400)
        var expected = a; expected.sourceStartTicks = 160
        XCTAssertEqual(edit.replacement,expected)
        let result = try edit.applying(to: original)
        XCTAssertEqual(result.assets,original.assets)
        XCTAssertEqual(result.clips,[b,audio,expected])
        XCTAssertEqual(result.transitions,original.transitions)
        XCTAssertEqual(try result.transitionWindows(),try original.transitionWindows())
        let before = try XCTUnwrap(a.timeMap), after = try XCTUnwrap(expected.timeMap)
        XCTAssertEqual(after.timelineStart,before.timelineStart)
        XCTAssertEqual(after.timelineEnd,before.timelineEnd)
        for tick in 300..<900 {
            let t=Int64(tick)
            XCTAssertEqual(after.sourceSample(atTimelineTick:t),try XCTUnwrap(before.sourceSample(atTimelineTick:t))+60)
        }
        for (tick,source) in [(300,160),(399,358),(400,360),(899,759)] {
            XCTAssertEqual(after.sourceSample(atTimelineTick:Int64(tick)),Int64(source))
        }
        XCTAssertNil(after.sourceSample(atTimelineTick:900))
        XCTAssertEqual(after.sourceBoundary(atTimelineTick:900),760)
        XCTAssertEqual(try CaptionTimeline.projected(project:original).first?.startTicks,330)
        XCTAssertEqual(try CaptionTimeline.projected(project:result).first?.startTicks,300)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(result)),result)
        var history=try ProjectHistory(original)
        try history.edit { $0=try edit.applying(to:$0) }
        XCTAssertEqual(history.current,result)
        history.undo();XCTAssertEqual(history.current,original)
        history.redo();XCTAssertEqual(history.current,result)
    }

    func testHandleBoundsAndStaleOrUnrelatedEdits() throws {
        let (original,a,b,_) = try fixture()
        for start in [Int64(-1),1401,Int64.max] {
            XCTAssertThrowsError(try SourceSlipEdit.prepare(in:original,clipID:a.id,sourceStartTicks:start)) {
                XCTAssertEqual($0 as? SourceSlipError,.outsideHandles)
            }
        }
        for start in [Int64(0),1400] {
            let edit=try SourceSlipEdit.prepare(in:original,clipID:a.id,sourceStartTicks:start)
            XCTAssertEqual(try edit.applying(to:original).clips.last?.sourceStartTicks,start)
        }
        let edit=try SourceSlipEdit.prepare(in:original,clipID:a.id,sourceStartTicks:160)
        var live=original
        live.clips[0].sourceStartTicks=1000
        live.assets[0].captionCues=[.init(startTicks:180,durationTicks:20,text:"updated cue")]
        let merged=try edit.applying(to:live)
        XCTAssertEqual(merged.clips[0],live.clips[0]);XCTAssertEqual(merged.assets,live.assets)
        var stale=original;stale.clips[2].sourceStartTicks=120
        XCTAssertThrowsError(try edit.applying(to:stale)) {XCTAssertEqual($0 as? SourceSlipError,.staleTarget)}
        stale=original;stale.assets[0].filename="replacement.mov"
        XCTAssertThrowsError(try edit.applying(to:stale)) {XCTAssertEqual($0 as? SourceSlipError,.staleTarget)}
        // No-op is not a history entry or loss of redo.
        var history=try ProjectHistory(original)
        try history.edit { $0=try edit.applying(to:$0) };history.undo()
        let noop=try SourceSlipEdit.prepare(in:history.current,clipID:a.id,sourceStartTicks:100)
        try history.edit { $0=try noop.applying(to:$0) }
        XCTAssertTrue(history.canRedo);XCTAssertEqual(history.current,original)
        XCTAssertEqual(b.timelineStartTicks,900)
    }

    func testSourceAnchorsRestrictHandlesAndProtectedContentRequiresReview() throws {
        var (project,a,_,_) = try fixture()
        project.clips[2].audioEnvelope=try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks:80,sourceDurationTicks:820,gainPercent:80,fadeInTicks:100,fadeOutTicks:100))
        project.clips[2].motion=ClipMotion(preset:.pushIn,sourceStartTicks:50,sourceEndTicks:800)
        let edit=try SourceSlipEdit.prepare(in:project,clipID:a.id,sourceStartTicks:200)
        XCTAssertEqual(edit.availableStarts,80...200)
        XCTAssertEqual(edit.replacement.motion,project.clips[2].motion)
        XCTAssertEqual(edit.replacement.audioEnvelope,project.clips[2].audioEnvelope)
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:project,clipID:a.id,sourceStartTicks:79))
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:project,clipID:a.id,sourceStartTicks:201))
        project.clips[2].privacyMask=try XCTUnwrap(PrivacyMask(style:.cover,region:UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2)!))
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:project,clipID:a.id,sourceStartTicks:160)) {XCTAssertEqual($0 as? SourceSlipError,.sourceReviewRequired)}
        project.clips[2].privacyMask=nil
        project.clips[2].cleanPlate=try XCTUnwrap(CleanPlate(region:UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2)!,referenceSourceTick:40))
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:project,clipID:a.id,sourceStartTicks:160)) {XCTAssertEqual($0 as? SourceSlipError,.sourceReviewRequired)}
        let photo=MediaAsset(filename:"still.png",kind:.image,durationTicks:1200)
        let still=Clip(assetID:photo.id,sourceDurationTicks:600)
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:Project(assets:[photo],clips:[still]),clipID:still.id,sourceStartTicks:20)) {XCTAssertEqual($0 as? SourceSlipError,.unsupportedClip)}
        a.velocityPlan=nil;a.reversed=true
        XCTAssertThrowsError(try SourceSlipEdit.prepare(in:Project(assets:[project.assets[0]],clips:[a]),clipID:a.id,sourceStartTicks:160)) {XCTAssertEqual($0 as? SourceSlipError,.unsupportedClip)}
    }

    func testMatteHandlesMatchValidatedCoverageAndRejectReplacedCoverageAsset() throws {
        let source = MediaAsset(filename: "foreground.mov", kind: .video, durationTicks: 2400)
        let mask = MediaAsset(filename: "mask.mov", kind: .subjectMatte, durationTicks: 1200)
        let matte = try XCTUnwrap(SubjectMatte(assetID: mask.id, sourceStartTicks: 300, sourceDurationTicks: 1200))
        let clip = Clip(assetID: source.id, sourceStartTicks: 360, sourceDurationTicks: 600, subjectMatte: matte)
        let project = Project(assets: [source, mask], clips: [clip])
        try project.validate()

        // Before: the source-only handle formula advertised 0...1800,
        // although the actual project validator rejects 299 and 901.
        let oldRange: ClosedRange<Int64> = 0...(source.durationTicks - clip.sourceDurationTicks)
        for start in [Int64(299), 901] {
            XCTAssertTrue(oldRange.contains(start))
            var invalid = project
            invalid.clips[0].sourceStartTicks = start
            XCTAssertThrowsError(try invalid.validate()) {
                XCTAssertEqual($0 as? TimelineError, .invalidSubjectMatte)
            }
            XCTAssertThrowsError(try SourceSlipEdit.prepare(in: project, clipID: clip.id, sourceStartTicks: start)) {
                XCTAssertEqual($0 as? SourceSlipError, .outsideHandles)
            }
        }
        // Both actual inclusive handle endpoints are admissible without
        // changing the zero-origin matte, source asset or timeline.
        for start in [Int64(300), 900] {
            let edit = try SourceSlipEdit.prepare(in: project, clipID: clip.id, sourceStartTicks: start)
            XCTAssertEqual(edit.availableStarts, 300...900)
            let applied = try edit.applying(to: project)
            XCTAssertEqual(applied.clips[0].sourceStartTicks, start)
            XCTAssertEqual(applied.clips[0].subjectMatte, matte)
            XCTAssertEqual(applied.assets, project.assets)
            XCTAssertEqual(applied.clips[0].timelineDurationTicks, clip.timelineDurationTicks)
            XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(applied)), applied)
        }

        let reviewed = try SourceSlipEdit.prepare(in: project, clipID: clip.id, sourceStartTicks: 600)
        var stale = project
        stale.assets[1].filename = "different-mask.mov"
        try stale.validate() // same ID, kind and length is still graph-valid
        XCTAssertThrowsError(try reviewed.applying(to: stale)) {
            XCTAssertEqual($0 as? SourceSlipError, .staleTarget)
        }

        var anchored = project
        anchored.clips[0].audioEnvelope = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: 360,
            sourceDurationTicks: 1020, gainPercent: 80, fadeInTicks: 0, fadeOutTicks: 0))
        let intersection = try SourceSlipEdit.prepare(in: anchored, clipID: clip.id, sourceStartTicks: 780)
        XCTAssertEqual(intersection.availableStarts, 360...780)
        XCTAssertEqual(try intersection.applying(to: anchored).clips[0].audioEnvelope, anchored.clips[0].audioEnvelope)
    }

    func testAudioConstantRateAndStaleProtection()throws {
        let sound=MediaAsset(filename:"track.wav",kind:.audio,durationTicks:1200)
        let speed=PlaybackSpeed.double
        let clip=Clip(assetID:sound.id,sourceStartTicks:0,sourceDurationTicks:400,timelineStartTicks:80,playbackSpeed:speed)
        let project=Project(assets:[sound],clips:[clip])
        let edit=try SourceSlipEdit.prepare(in:project,clipID:clip.id,sourceStartTicks:800)
        let result=try edit.applying(to:project),map=try XCTUnwrap(result.clips.first?.timeMap)
        XCTAssertEqual(map.timelineStart,80);XCTAssertEqual(map.timelineEnd,280)
        XCTAssertEqual(map.sourceSample(atTimelineTick:80),800)
        XCTAssertEqual(map.sourceSample(atTimelineTick:279),1198)
        XCTAssertNil(map.sourceSample(atTimelineTick:280))
        let (original,a,_,_)=try fixture()
        let reviewed=try SourceSlipEdit.prepare(in:original,clipID:a.id,sourceStartTicks:160)
        var protected=original
        protected.clips[2].privacyMask=try XCTUnwrap(PrivacyMask(style:.cover,region:UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2)!))
        XCTAssertThrowsError(try reviewed.applying(to:protected)) {XCTAssertEqual($0 as? SourceSlipError,.staleTarget)}
    }

}
