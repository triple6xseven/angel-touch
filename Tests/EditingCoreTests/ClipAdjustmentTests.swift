import XCTest
@testable import EditingCore

final class ClipAdjustmentTests:XCTestCase {
    func testNeutralSettingsAndSourceSpecificAdjustments() throws {
        let media=MediaAsset(filename:"source.mov",kind:.video,durationTicks:2400)
        let neutral=Clip(assetID:media.id,sourceDurationTicks:2400,visualLayout:ClipVisualLayout(),
            audioEnvelope:ClipAudioEnvelope(sourceStartTicks:0,sourceDurationTicks:2400,gainPercent:100,fadeInTicks:0,fadeOutTicks:0),
            motion:ClipMotion(preset:.custom,sourceStartTicks:0,sourceEndTicks:2400,curve:.neutral))
        XCTAssertEqual(ClipAdjustment.active(in:neutral,asset:media),[])
        let glow=try XCTUnwrap(TimedPictureEffect(style:.cinematicGlow,intensityPercent:60,envelope:.steady,sourceStart:0,sourceDuration:600))
        let grain=try XCTUnwrap(TimedPictureEffect(style:.filmGrain,intensityPercent:60,envelope:.steady,sourceStart:0,sourceDuration:2400))
        let zero=try XCTUnwrap(TimedPictureEffect(style:.rgbSplit,intensityPercent:80,envelope:.custom,sourceStart:0,sourceDuration:2400,controlPoints:[0,0,0,0,0]))
        let left=Clip(assetID:media.id,sourceDurationTicks:600,pictureEffectStack:[glow,grain,zero])
        let right=Clip(assetID:media.id,sourceStartTicks:600,sourceDurationTicks:1800,timelineStartTicks:600,pictureEffectStack:[glow,grain,zero])
        let project=Project(assets:[media],clips:[left,right],transitions:[ClipTransition(fromClipID:left.id,toClipID:right.id,durationTicks:120)])
        let index=TimelinePresentationIndex(project)
        XCTAssertEqual(index[left.id]?.adjustments,[.trim,.picture(.cinematicGlow),.picture(.filmGrain),.transitionOut])
        XCTAssertEqual(index[right.id]?.adjustments,[.trim,.picture(.filmGrain),.transitionIn])
    }

    func testTrimmedFadeAndPhotoVirtualLengthDoNotInflateCount() throws {
        let audio=MediaAsset(filename:"audio.m4a",kind:.audio,durationTicks:3600)
        let envelope=try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks:0,sourceDurationTicks:3600,gainPercent:100,fadeInTicks:600,fadeOutTicks:600))
        let middle=Clip(assetID:audio.id,sourceStartTicks:600,sourceDurationTicks:2400,audioEnvelope:envelope)
        XCTAssertEqual(ClipAdjustment.active(in:middle,asset:audio),[.trim])
        let edge=Clip(assetID:audio.id,sourceDurationTicks:600,audioEnvelope:envelope)
        XCTAssertEqual(ClipAdjustment.active(in:edge,asset:audio),[.trim,.audioMix])
        let image=MediaAsset(filename:"photo.png",kind:.image,durationTicks:3600)
        let still=Clip(assetID:image.id,sourceDurationTicks:1800)
        XCTAssertEqual(ClipAdjustment.active(in:still,asset:image),[])
    }

    func testInlineTrimCannotStealCenterTarget() {
        for width in [43.0,44,87,88,100,131.99] {XCTAssertFalse(TimelineControlGeometry.inlineTrimHandles(width:width))}
        for width in [132.0,133,300] {XCTAssertTrue(TimelineControlGeometry.inlineTrimHandles(width:width));XCTAssertGreaterThanOrEqual(width-88,44)}
        XCTAssertFalse(TimelineControlGeometry.inlineTrimHandles(width:.nan))
    }
}
