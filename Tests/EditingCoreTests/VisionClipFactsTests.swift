// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionClipFactsTests: XCTestCase {
    func testExactSourceAndTimelineFactsUseCanonicalTimeMap() throws {
        let asset = MediaAsset(filename: "owned.mp4", kind: .video, durationTicks: 3600)
        let clip = Clip(assetID: asset.id,sourceStartTicks:600,sourceDurationTicks:900,
                        timelineStartTicks:300,playbackSpeed:.half)
        let facts = try XCTUnwrap(VisionClipFacts(clip:clip,asset:asset))
        XCTAssertEqual(facts.source, 600..<1500)
        XCTAssertEqual(facts.timeline, 300..<2100)
        XCTAssertEqual(facts.rate, .constant(.half))
        XCTAssertEqual(facts.grade, .neutral)
        XCTAssertNil(facts.storedCueCount)
        XCTAssertNil(facts.envelope)
    }

    func testNoFabricatedFactsForMismatchedOrOutOfRangeSource() {
        let asset = MediaAsset(filename:"owned.wav",kind:.audio,durationTicks:600)
        XCTAssertNil(VisionClipFacts(clip:Clip(assetID:UUID(),sourceDurationTicks:600),asset:asset))
        XCTAssertNil(VisionClipFacts(clip:Clip(assetID:asset.id,sourceStartTicks:1,sourceDurationTicks:600),asset:asset))
        let invalid = Clip(assetID:asset.id,sourceStartTicks:Int64.max,sourceDurationTicks:2)
        XCTAssertNil(VisionClipFacts(clip:invalid,asset:asset))
    }

    func testHonestStoredCueAndAudioEnvelopeFacts() throws {
        let asset = MediaAsset(filename:"owned.wav",kind:.audio,durationTicks:2400,captionCues:[])
        let envelope = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks:0,sourceDurationTicks:2400,
            gainPercent:50,fadeInTicks:600,fadeOutTicks:300))
        let clip = Clip(assetID:asset.id,sourceStartTicks:300,sourceDurationTicks:1200,
                        audioEnvelope:envelope)
        let facts = try XCTUnwrap(VisionClipFacts(clip:clip,asset:asset))
        XCTAssertNil(facts.grade)
        XCTAssertEqual(facts.storedCueCount,0)
        XCTAssertEqual(facts.envelope,envelope)
        XCTAssertEqual(facts.envelope?.gain(atExactSourceTick:300),0.25)
        XCTAssertEqual(facts.source,300..<1500)
    }

    func testReverseAndMultiZoneStateAreNotInferredFromFilename() throws {
        let asset = MediaAsset(filename:"webcam.mp4",kind:.video,durationTicks:1200)
        let reverse = Clip(assetID:asset.id,sourceDurationTicks:600,reversed:true)
        let facts = try XCTUnwrap(VisionClipFacts(clip:reverse,asset:asset))
        XCTAssertEqual(facts.rate,.reverse)
        XCTAssertNil(facts.cameraFraction)
        let layout = try XCTUnwrap(ClipVisualLayout(webcam:.full,cameraFraction:0.23))
        let multi = Clip(assetID:asset.id,sourceDurationTicks:600,visualLayout:layout)
        XCTAssertEqual(VisionClipFacts(clip:multi,asset:asset)?.cameraFraction,0.23)
    }
}
