import Foundation
import XCTest
@testable import EditingCore

final class ClipAudioEnvelopeTests: XCTestCase {
    private let legacyJSON = """
    {
      "version": 1,
      "timescale": 600,
      "canvasWidth": 1080,
      "canvasHeight": 1920,
      "assets": [{
        "id": "00000000-0000-0000-0000-000000000001",
        "filename": "capture.mov",
        "kind": "video",
        "durationTicks": 1800
      }],
      "clips": [{
        "id": "00000000-0000-0000-0000-000000000002",
        "assetID": "00000000-0000-0000-0000-000000000001",
        "sourceStartTicks": 120,
        "sourceDurationTicks": 600,
        "timelineStartTicks": 30,
        "track": 0,
        "reversed": false
      }]
    }
    """

    private func fixture() throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(legacyJSON.utf8))
    }

    private func envelope(start: Int64 = 120, duration: Int64 = 600,
                          gain: Int = 50, fadeIn: Int64 = 180, fadeOut: Int64 = 120) throws -> ClipAudioEnvelope {
        try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: start, sourceDurationTicks: duration,
                                        gainPercent: gain, fadeInTicks: fadeIn, fadeOutTicks: fadeOut))
    }

    func testLegacyProjectDecodesNilAndOmitsNewKey() throws {
        let project = try fixture()
        XCTAssertNil(project.clips[0].audioEnvelope)
        let data = try JSONEncoder().encode(project)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let clips = try XCTUnwrap(object["clips"] as? [[String: Any]])
        XCTAssertNil(clips[0]["audioEnvelope"])
        XCTAssertEqual(object["version"] as? Int, 1)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: data), project)
    }

    func testGainAndFadeBoundariesAreLinearAbsoluteSourceTime() throws {
        let e = try envelope()
        XCTAssertEqual(e.breakpointTicks, [120, 300, 600, 720])
        XCTAssertEqual(e.sourceEndTicks, 720)
        for (tick, expected) in [(119.0, 0.0), (120, 0), (165, 0.125), (210, 0.25),
                                 (255, 0.375), (300, 0.5), (420, 0.5), (600, 0.5),
                                 (630, 0.375), (660, 0.25), (690, 0.125), (720, 0), (721, 0)] {
            XCTAssertEqual(e.gain(atSourceTick: tick), expected, accuracy: 1e-14)
            XCTAssertEqual(e.gain(atExactSourceTick: Int64(tick)), expected, accuracy: 1e-14)
        }
        XCTAssertEqual(e.gain(atSourceTick: 120.5), 0.5 * 0.5 / 180, accuracy: 1e-14)
        XCTAssertEqual(e.gain(atSourceTick: 719.5), 0.5 * 0.5 / 120, accuracy: 1e-14)
        for value in [Double.nan, .infinity, -.infinity, -1, 720.001, Double(Int64.max)] {
            XCTAssertEqual(e.gain(atSourceTick: value), 0)
        }
    }

    func testConstantMuteAndFadesSharingBoundary() throws {
        let unity = try envelope(gain: 100, fadeIn: 0, fadeOut: 0)
        XCTAssertEqual(unity.breakpointTicks, [120, 720])
        XCTAssertEqual(unity.gain(atSourceTick: 120), 1)
        XCTAssertEqual(unity.gain(atSourceTick: 720), 1) // closed evaluation boundary only
        let muted = try envelope(gain: 0)
        for tick in muted.breakpointTicks { XCTAssertEqual(muted.gain(atExactSourceTick: tick), 0) }
        let triangular = try envelope(gain: 75, fadeIn: 240, fadeOut: 360)
        XCTAssertEqual(triangular.breakpointTicks, [120, 360, 720])
        XCTAssertEqual(triangular.gain(atExactSourceTick: 360), 0.75)
        XCTAssertEqual(triangular.gain(atExactSourceTick: 240), 0.375)
        XCTAssertEqual(triangular.gain(atExactSourceTick: 540), 0.375)
        let allIn = try envelope(gain: 100, fadeIn: 600, fadeOut: 0)
        let allOut = try envelope(gain: 100, fadeIn: 0, fadeOut: 600)
        XCTAssertEqual(allIn.breakpointTicks, [120, 720])
        XCTAssertEqual(allOut.breakpointTicks, [120, 720])
        XCTAssertEqual(allIn.gain(atExactSourceTick: 720), 1)
        XCTAssertEqual(allOut.gain(atExactSourceTick: 120), 1)
        XCTAssertEqual(allOut.gain(atExactSourceTick: 720), 0)
        XCTAssertEqual(allIn.gain(atExactSourceTick: 120), 0)
    }

    func testSourceTicksNearInt64MaxPreserveTinyRampKnots() throws {
        let e = try envelope(start: Int64.max - 6, duration: 6, gain: 100, fadeIn: 3, fadeOut: 2)
        XCTAssertEqual(e.sourceEndTicks, Int64.max)
        XCTAssertEqual(e.breakpointTicks, [Int64.max - 6, Int64.max - 3, Int64.max - 2, Int64.max])
        XCTAssertEqual(e.gain(atExactSourceTick: Int64.max - 5), 1.0 / 3, accuracy: 1e-14)
        XCTAssertEqual(e.gain(atExactSourceTick: Int64.max - 1), 0.5)
        XCTAssertEqual(e.gain(atExactSourceTick: Int64.max), 0)
        XCTAssertEqual(e.gain(atExactSourceTick: Int64.min), 0)
        // Largest exact positive Double integer below Int64.max is valid.
        let largeTick = Int64.max - 1023
        let large = try envelope(start: largeTick - 1, duration: 2, gain: 100, fadeIn: 2, fadeOut: 0)
        XCTAssertEqual(large.gain(atSourceTick: Double(largeTick)), 0.5)
        XCTAssertEqual(large.gain(atSourceTick: Double(Int64.max)), 0)
    }

    func testInitializerAndDecoderRejectMalformedEnvelopeAndOverflow() throws {
        let invalid: [(Int64, Int64, Int, Int64, Int64)] = [
            (-1, 1, 50, 0, 0), (0, 0, 50, 0, 0), (0, -1, 50, 0, 0),
            (Int64.min, Int64.min, -1, Int64.min, Int64.min),
            (Int64.max, 1, 50, 0, 0), (1, Int64.max, 50, 0, 0),
            (0, 1, -1, 0, 0), (0, 1, 101, 0, 0), (0, 1, Int.max, 0, 0),
            (0, 1, 50, -1, 0), (0, 1, 50, 0, -1), (0, 1, 50, 2, 0),
            (0, 1, 50, 1, 1), (0, Int64.max, 50, Int64.max, 1),
            (0, 2, 50, Int64.max, Int64.max), (0, 1, 50, Int64.min, 0)
        ]
        for (start, duration, gain, fadeIn, fadeOut) in invalid {
            XCTAssertNil(ClipAudioEnvelope(sourceStartTicks: start, sourceDurationTicks: duration,
                                           gainPercent: gain, fadeInTicks: fadeIn, fadeOutTicks: fadeOut))
            let json = """
            {"sourceStartTicks":\(start),"sourceDurationTicks":\(duration),"gainPercent":\(gain),
             "fadeInTicks":\(fadeIn),"fadeOutTicks":\(fadeOut)}
            """
            XCTAssertThrowsError(try JSONDecoder().decode(ClipAudioEnvelope.self, from: Data(json.utf8)), json)
        }
        for invalidJSON in [
            #"{"sourceStartTicks":0,"sourceDurationTicks":1,"gainPercent":50.5,"fadeInTicks":0,"fadeOutTicks":0}"#,
            #"{"sourceStartTicks":0,"sourceDurationTicks":1,"gainPercent":50,"fadeInTicks":0}"#
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(ClipAudioEnvelope.self, from: Data(invalidJSON.utf8)))
        }
    }

    func testSettingEnvelopesAnchorsCurrentSelectionAndClearsUnity() throws {
        var p = try fixture()
        let id = p.clips[0].id
        try p.setAudioEnvelope(clipID: id, gainPercent: 50, fadeInTicks: 180, fadeOutTicks: 120)
        XCTAssertEqual(p.clips[0].audioEnvelope, try envelope())
        try p.trim(clipID: id, sourceStartTicks: 240, sourceDurationTicks: 180)
        XCTAssertEqual(p.clips[0].audioEnvelope, try envelope())
        try p.setAudioEnvelope(clipID: id, gainPercent: 75, fadeInTicks: 60, fadeOutTicks: 30)
        XCTAssertEqual(p.clips[0].audioEnvelope, try envelope(start: 240, duration: 180, gain: 75, fadeIn: 60, fadeOut: 30))
        try p.setAudioEnvelope(clipID: id, gainPercent: 100, fadeInTicks: 0, fadeOutTicks: 0)
        XCTAssertNil(p.clips[0].audioEnvelope)
        try p.setAudioEnvelope(clipID: id, gainPercent: 0, fadeInTicks: 0, fadeOutTicks: 0)
        XCTAssertEqual(p.clips[0].audioEnvelope?.gainPercent, 0)
        try p.validate()
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testSplitTrimAndDuplicatePreserveOriginalAudibleWaveform() throws {
        var p = try fixture()
        let id = p.clips[0].id
        try p.setAudioEnvelope(clipID: id, gainPercent: 50, fadeInTicks: 180, fadeOutTicks: 120)
        let original = try XCTUnwrap(p.clips[0].audioEnvelope)
        // Split inside the fade-in, not at a plateau. Re-anchoring either
        // descendant would cause a discontinuity or restart its fade.
        let right = try p.split(clipID: id, atTimelineTick: 75)
        try p.trim(clipID: right, sourceStartTicks: 180, sourceDurationTicks: 450)
        let copy = try p.duplicate(clipID: right)
        XCTAssertEqual(p.clips.count, 3)
        XCTAssertEqual(p.clips.first(where: { $0.id == right })?.audioEnvelope, original)
        XCTAssertEqual(p.clips.first(where: { $0.id == copy })?.audioEnvelope, original)
        for clip in p.clips {
            let copied = try XCTUnwrap(clip.audioEnvelope)
            XCTAssertEqual(copied, original)
            let end = clip.sourceStartTicks + clip.sourceDurationTicks
            for sourceTick in clip.sourceStartTicks...end {
                XCTAssertEqual(copied.gain(atExactSourceTick: sourceTick),
                               original.gain(atExactSourceTick: sourceTick))
            }
        }
        try p.validate()
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testInvalidAnchorCoverageAndAssetBoundsRejected() throws {
        var p = try fixture()
        for invalid in [try envelope(start: 121, duration: 600),
                        try envelope(start: 0, duration: 719),
                        try envelope(start: 0, duration: 1801)] {
            p.clips[0].audioEnvelope = invalid
            XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOutsideRange) }
            XCTAssertThrowsError(try JSONEncoder().encode(p))
        }
        p.clips[0].audioEnvelope = try envelope(start: 0, duration: 1800)
        try p.validate()
        // The serialized envelope is valid in isolation, but it does not
        // cover the modified clip. Project decoding must reject this too.
        p.clips[0].audioEnvelope = try envelope()
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
        var clips = try XCTUnwrap(raw["clips"] as? [[String: Any]])
        clips[0]["sourceStartTicks"] = 119
        raw["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: raw))) {
            XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOutsideRange)
        }
    }

    func testAudioAndVideoAllowedButImageAndReverseFailTransactionally() throws {
        var p = try fixture()
        p.assets[0].kind = .audio
        let id = p.clips[0].id
        try p.setAudioEnvelope(clipID: id, gainPercent: 60, fadeInTicks: 120, fadeOutTicks: 90)
        let before = p
        XCTAssertThrowsError(try p.reverse(clipID: id)) { XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOnReversedClip) }
        XCTAssertEqual(p, before)
        // Manual construction/decoding cannot sneak an illegal state through validate.
        p.clips[0].reversed = true
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOnReversedClip) }
        p = before
        p.assets[0].kind = .image
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOnImage) }
        p.clips[0].audioEnvelope = nil
        let imageBefore = p
        XCTAssertThrowsError(try p.setAudioEnvelope(clipID: id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)) {
            XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOnImage)
        }
        XCTAssertEqual(p, imageBefore)
        try p.setAudioEnvelope(clipID: id, gainPercent: 100, fadeInTicks: 0, fadeOutTicks: 0)
        XCTAssertEqual(p, imageBefore)
        p.assets[0].kind = .video
        try p.reverse(clipID: id)
        let reversed = p
        XCTAssertThrowsError(try p.setAudioEnvelope(clipID: id, gainPercent: 90, fadeInTicks: 0, fadeOutTicks: 0)) {
            XCTAssertEqual($0 as? TimelineError, .audioEnvelopeOnReversedClip)
        }
        XCTAssertEqual(p, reversed)
    }

    func testInvalidSetterLeavesProjectAndHistoryUntouched() throws {
        let p = try fixture()
        let id = p.clips[0].id
        var history = try ProjectHistory(p)
        XCTAssertThrowsError(try history.edit {
            try $0.setAudioEnvelope(clipID: id, gainPercent: 50, fadeInTicks: 301, fadeOutTicks: 300)
        }) { XCTAssertEqual($0 as? TimelineError, .invalidAudioEnvelope) }
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(history.current, p)
        try history.edit { try $0.setAudioEnvelope(clipID: id, gainPercent: 50, fadeInTicks: 180, fadeOutTicks: 120) }
        let edited = history.current
        XCTAssertNotEqual(edited, p)
        XCTAssertTrue(history.canUndo)
        history.undo()
        XCTAssertEqual(history.current, p)
        XCTAssertTrue(history.canRedo)
        history.redo()
        XCTAssertEqual(history.current, edited)
        XCTAssertThrowsError(try history.edit {
            try $0.setAudioEnvelope(clipID: UUID(), gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        }) { XCTAssertEqual($0 as? TimelineError, .missingClip) }
        XCTAssertEqual(history.current, edited)
    }

    func testEverySmallFadeShapeMatchesIndependentPointwiseDefinition() throws {
        for duration in 1...8 {
            for i in 0...duration {
                for o in 0...(duration - i) {
                    for gain in [0, 1, 50, 99, 100] {
                        let e = try envelope(start: 100, duration: Int64(duration), gain: gain,
                                             fadeIn: Int64(i), fadeOut: Int64(o))
                        XCTAssertEqual(e.breakpointTicks, Array(Set(e.breakpointTicks)).sorted())
                        for quarter in 0...(duration * 4) {
                            let elapsed = Double(quarter) / 4
                            let fromStart = i == 0 ? 1 : min(1, elapsed / Double(i))
                            let fromEnd = o == 0 ? 1 : min(1, (Double(duration) - elapsed) / Double(o))
                            let expected = Double(gain) / 100 * min(fromStart, fromEnd)
                            XCTAssertEqual(e.gain(atSourceTick: 100 + elapsed), expected, accuracy: 1e-14)
                        }
                    }
                }
            }
        }
    }
}
