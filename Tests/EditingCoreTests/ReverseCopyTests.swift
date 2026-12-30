import Foundation
import XCTest
@testable import EditingCore

final class ReverseCopyTests:XCTestCase {
    private func fixture() -> (Project,Clip) {
        let asset=MediaAsset(filename:"source.mov",kind:.video,durationTicks:2400)
        let clip=Clip(assetID:asset.id,sourceStartTicks:300,sourceDurationTicks:900,timelineStartTicks:600)
        let after=Clip(assetID:asset.id,sourceDurationTicks:900,timelineStartTicks:1500)
        let audio=MediaAsset(filename:"b.wav",kind:.audio,durationTicks:3000)
        return (Project(assets:[asset,audio],clips:[clip,after,Clip(assetID:audio.id,sourceDurationTicks:3000,track:1)],canvasWidth:1080,canvasHeight:1920),clip)
    }
    func testCopyPreservesTimelineAndTransitionAndUndo() throws {
        var (p,clip)=fixture()
        try p.setTransition(into:p.clips[1].id,durationTicks:120,style:.white)
        let plan=try ReverseCopyPlan(project:p,selectedClipID:clip.id)
        XCTAssertEqual(plan.frameCount,45)
        XCTAssertEqual(plan.isolated.clips[0].sourceStartTicks,300)
        XCTAssertEqual(plan.isolated.clips[0].timelineStartTicks,0)
        XCTAssertEqual(plan.isolated.assets.count,1)
        XCTAssertEqual(plan.chunks.flatMap{Array($0.reversed())},Array((0..<45).reversed()))
        let derived=MediaAsset(filename:"Reverse.mp4",kind:.video,durationTicks:900)
        let changed=try plan.completing(with:derived)
        XCTAssertEqual(changed.assets.dropLast(),p.assets[...])
        XCTAssertEqual(changed.clips[0].assetID,derived.id)
        XCTAssertEqual(changed.clips[0].id,clip.id)
        XCTAssertEqual(changed.clips[0].sourceStartTicks,0)
        XCTAssertEqual(changed.clips[0].timelineStartTicks,clip.timelineStartTicks)
        XCTAssertEqual(changed.clips[0].timelineDurationTicks,clip.timelineDurationTicks)
        XCTAssertEqual(changed.clips.dropFirst(),p.clips.dropFirst())
        XCTAssertEqual(try changed.transitionWindows(),try p.transitionWindows())
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(changed)),changed)
        var history=try ProjectHistory(p)
        try history.edit{$0=changed};history.undo();XCTAssertEqual(history.current,p)
        history.redo();XCTAssertEqual(history.current,changed)
        XCTAssertThrowsError(try plan.completing(with:p.assets[0]))
    }
    func testSafeRefusalsAndRetime() throws {
        var (p,clip)=fixture()
        p.assets[0].captionCues=[CaptionCue(startTicks:0,durationTicks:300,text:"Outside")]
        XCTAssertNoThrow(try ReverseCopyPlan(project:p,selectedClipID:clip.id))
        p.assets[0].captionCues=[CaptionCue(startTicks:299,durationTicks:2,text:"Overlap")]
        XCTAssertThrowsError(try ReverseCopyPlan(project:p,selectedClipID:clip.id)) {XCTAssertEqual($0 as? ReverseCopyError,.captions)}
        p.assets[0].captionCues=nil
        let overlapping=Clip(assetID:p.assets[0].id,sourceDurationTicks:300,timelineStartTicks:700,track:2)
        p.clips.append(overlapping)
        XCTAssertThrowsError(try ReverseCopyPlan(project:p,selectedClipID:clip.id)) {XCTAssertEqual($0 as? ReverseCopyError,.unsupportedClip)}
        p.clips.removeLast()
        p.canvasWidth=2160;p.canvasHeight=3840
        XCTAssertThrowsError(try ReverseCopyPlan(project:p,selectedClipID:clip.id)) {XCTAssertEqual($0 as? ReverseCopyError,.resolution)}
        p.canvasWidth=1080;p.canvasHeight=1920
        try p.setPlaybackSpeed(clipID:clip.id,speed:.half)
        let retimed=try ReverseCopyPlan(project:p,selectedClipID:clip.id)
        XCTAssertEqual(retimed.duration,1800)
        XCTAssertEqual(retimed.isolated.clips[0].playbackSpeed,.half)
        let derived=MediaAsset(filename:"Reverse.mp4",kind:.video,durationTicks:1800)
        XCTAssertNil(try retimed.completing(with:derived).clips[0].playbackSpeed)
    }
    func testPCMChannelsTrimsGapAndOverlap() throws {
        func data(_ frames:[(UInt8,UInt8)]) -> Data {Data(frames.flatMap{[$0.0,0,$0.1,0]})}
        var pcm=try ReverseStereoPCM(frameCount:8)
        try pcm.insert(data([(99,99),(1,10),(2,20),(3,30)]),rawStart:-1,validStart:0,validEnd:3)
        try pcm.insert(data([(6,60),(7,70),(8,80),(88,88)]),rawStart:5,validStart:5,validEnd:8)
        XCTAssertEqual(pcm.reversedPCM,data([(8,80),(7,70),(6,60),(0,0),(0,0),(3,30),(2,20),(1,10)]))
        XCTAssertTrue(pcm.covers(0,3));XCTAssertTrue(pcm.covers(5,8));XCTAssertFalse(pcm.covers(0,8))
        XCTAssertEqual(pcm.waveData().count,44+32)
        XCTAssertEqual(pcm.waveData().suffix(32),pcm.reversedPCM)
        XCTAssertThrowsError(try pcm.insert(data([(1,10)]),rawStart:2,validStart:2,validEnd:3))
        XCTAssertThrowsError(try ReverseStereoPCM(frameCount:480001))
    }
}
