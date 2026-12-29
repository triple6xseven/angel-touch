import Foundation
import XCTest
@testable import EditingCore

final class FreezeFrameEditTests: XCTestCase {
    private func fixture() -> Project {
        let video = MediaAsset(filename: "f.mov", kind: .video, durationTicks: 1800,
                               captionCues: [CaptionCue(startTicks: 300,durationTicks:600,text:"test")])
        let audio = MediaAsset(filename: "a.wav", kind: .audio, durationTicks: 1800)
        let overlay = MediaAsset(filename: "o.png", kind: .image, durationTicks: 1800)
        return Project(assets:[video,audio,overlay], clips:[
            Clip(assetID:video.id,sourceDurationTicks:1200),
            Clip(assetID:audio.id,sourceDurationTicks:1200,track:1),
            Clip(assetID:overlay.id,sourceDurationTicks:600,timelineStartTicks:200,track:2),
            Clip(assetID:video.id,sourceStartTicks:1200,sourceDurationTicks:600,timelineStartTicks:1200)
        ],canvasWidth:320,canvasHeight:180)
    }
    private var still: MediaAsset { MediaAsset(filename:"Freeze.png",kind:.image,durationTicks:1800) }

    func testGlobalRippleClosesNoSourceRangeAndPausesCaptions() throws {
        let p = fixture()
        let edit = try FreezeFrameInsertion(project:p,selectedClipID:p.clips[0].id,playhead:417,duration:600)
        XCTAssertEqual(edit.tick,400)
        let asset = still
        let result = try edit.completing(with:asset)
        let q = result.project
        XCTAssertEqual(q.assets.dropLast(),p.assets[...])
        let hold = try XCTUnwrap(q.clips.first { $0.id == result.clipID })
        XCTAssertEqual(hold.timelineStartTicks,400)
        XCTAssertEqual(hold.sourceDurationTicks,600)
        XCTAssertEqual(hold.track,0)
        XCTAssertEqual(hold.assetID,asset.id)
        XCTAssertTrue(q.clips.filter { $0.id != hold.id }.allSatisfy {
            $0.timelineStartTicks + $0.timelineDurationTicks <= 400 || $0.timelineStartTicks >= 1000
        })
        XCTAssertEqual(q.clips.filter { $0.assetID == p.assets[0].id }.map(\.sourceDurationTicks).reduce(0,+),1800)
        XCTAssertEqual(q.clips.filter { $0.assetID == p.assets[1].id }.map(\.sourceDurationTicks).reduce(0,+),1200)
        XCTAssertEqual(q.clips.filter { $0.assetID == p.assets[2].id }.map(\.sourceDurationTicks).reduce(0,+),600)
        XCTAssertEqual(q.clips.first { $0.id == p.clips[3].id }?.timelineStartTicks,1800)
        let cues = try CaptionTimeline.projected(project:q)
        XCTAssertTrue(cues.allSatisfy { $0.startTicks+$0.durationTicks <= 400 || $0.startTicks >= 1000 })
        XCTAssertEqual(cues.map(\.durationTicks).reduce(0,+),600)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(q)),q)
        var history = try ProjectHistory(p)
        try history.edit { $0 = q }
        history.undo(); XCTAssertEqual(history.current,p)
        history.redo(); XCTAssertEqual(history.current,q)
    }

    func testRejectTransitionAndFractionalRateBeforeImport() throws {
        var p = fixture()
        try p.setDip(into:p.clips[3].id,durationTicks:240)
        XCTAssertThrowsError(try FreezeFrameInsertion(project:p,selectedClipID:p.clips[0].id,playhead:1100,duration:600)) {
            XCTAssertEqual($0 as? FreezeFrameError,.transition)
        }
        let result = try FreezeFrameInsertion(project:p,selectedClipID:p.clips[0].id,playhead:600,duration:600).completing(with:still)
        XCTAssertEqual(try result.project.transitionWindows().map(\.cut),[1800])
        var fractional = fixture()
        let a = try XCTUnwrap(VelocityPiece(sourceTicks:1200,timelineTicks:900))
        fractional.clips[1].velocityPlan = try XCTUnwrap(VelocityPlan(pieces:[a]))
        XCTAssertThrowsError(try FreezeFrameInsertion(project:fractional,selectedClipID:fractional.clips[0].id,playhead:400,duration:600)) {
            XCTAssertEqual($0 as? FreezeFrameError,.incompatibleBoundary)
        }
    }

    func testNoInvalidMediaOrResolutionAndNonMutation() throws {
        var p = fixture()
        let before = p
        let edit = try FreezeFrameInsertion(project:p,selectedClipID:p.clips[0].id,playhead:0,duration:300)
        XCTAssertThrowsError(try edit.completing(with:p.assets[2]))
        XCTAssertThrowsError(try edit.completing(with:MediaAsset(filename:"audio.wav",kind:.audio,durationTicks:1800)))
        XCTAssertEqual(p,before)
        p.canvasWidth=3840;p.canvasHeight=2160
        XCTAssertThrowsError(try FreezeFrameInsertion(project:p,selectedClipID:p.clips[0].id,playhead:400,duration:600))
    }
}
