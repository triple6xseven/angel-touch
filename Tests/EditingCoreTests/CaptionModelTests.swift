// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class CaptionModelTests: XCTestCase {
    private func cue(_ start: Int64, _ duration: Int64, _ text: String = "speech") -> CaptionCue {
        CaptionCue(startTicks: start, durationTicks: duration, text: text)
    }

    private func project(_ cues: [CaptionCue]? = nil, kind: MediaAsset.Kind = .video,
                         duration: Int64 = 600) -> Project {
        let asset = MediaAsset(filename: "capture.mov", kind: kind, durationTicks: duration,
                               captionCues: cues)
        return Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: duration)])
    }

    func testLegacyProjectMigratesWithoutInventedCaptionsAndEmptyIsDistinct() throws {
        let raw = """
        {"version":1,"timescale":600,"canvasWidth":1080,"canvasHeight":1920,
         "assets":[{"id":"00000000-0000-0000-0000-000000000001","filename":"capture.mov",
                    "kind":"video","durationTicks":600}],"clips":[]}
        """
        var p = try JSONDecoder().decode(Project.self, from: Data(raw.utf8))
        XCTAssertNil(p.assets[0].captionCues)
        let bytes = try JSONEncoder().encode(p)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let oldAssets = try XCTUnwrap(original["assets"] as? [[String: Any]])
        XCTAssertNil(oldAssets[0]["captionCues"])

        try p.replaceCaptions(assetID: p.assets[0].id, sourceStartTicks: 0,
                              sourceDurationTicks: 600, with: [])
        XCTAssertEqual(p.assets[0].captionCues, [])
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(Project.formatVersion, 1)
    }

    func testReplaceInteriorPreservesBothBoundaryFragmentsAndUntouchedAssets() throws {
        let old = [cue(0, 100, "before"), cue(100, 200, "left"),
                   cue(340, 70, "right"), cue(500, 100, "after")]
        var p = project(old)
        let other = MediaAsset(filename: "other.m4a", kind: .audio, durationTicks: 600,
                               captionCues: [cue(150, 100, "other")])
        p.assets.append(other)
        let oldClips = p.clips
        let incoming = [cue(150, 70, "new one"), cue(230, 150, "new two")]

        try p.replaceCaptions(assetID: p.assets[0].id, sourceStartTicks: 150,
                              sourceDurationTicks: 230, with: incoming)
        var prefix = old[1]; prefix.durationTicks = 50
        var suffix = old[2]; suffix.startTicks = 380; suffix.durationTicks = 30
        XCTAssertEqual(p.assets[0].captionCues, [old[0], prefix] + incoming + [suffix, old[3]])
        XCTAssertEqual(p.assets[1], other)
        XCTAssertEqual(p.clips, oldClips)
        try p.validate()
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testSpanningCueSplitsIntoDistinctLegalOutsideFragments() throws {
        let spanning = cue(100, 300, "keep outside")
        var p = project([spanning])
        let new = cue(200, 100, "replace only middle")
        try p.replaceCaptions(assetID: p.assets[0].id, sourceStartTicks: 200,
                              sourceDurationTicks: 100, with: [new])
        let result = try XCTUnwrap(p.assets[0].captionCues)
        XCTAssertEqual(result.count, 3)
        guard result.count == 3 else { return }
        XCTAssertEqual(result[0].id, spanning.id)
        XCTAssertEqual(result[0].startTicks, 100)
        XCTAssertEqual(result[0].durationTicks, 100)
        XCTAssertEqual(result[0].text, spanning.text)
        XCTAssertEqual(result[1], new)
        XCTAssertNotEqual(result[2].id, spanning.id)
        XCTAssertNotEqual(result[2].id, new.id)
        XCTAssertEqual(result[2].startTicks, 300)
        XCTAssertEqual(result[2].durationTicks, 100)
        XCTAssertEqual(result[2].text, spanning.text)
        try p.validate()
    }

    func testTouchingBoundaryCuesAndReusingRemovedIDAreLegal() throws {
        let old = [cue(0, 20, "left"), cue(20, 10, "inside"), cue(30, 20, "right")]
        var p = project(old, kind: .audio)
        var edited = old[1]; edited.text = "replacement"
        try p.replaceCaptions(assetID: p.assets[0].id, sourceStartTicks: 20,
                              sourceDurationTicks: 10, with: [edited])
        XCTAssertEqual(p.assets[0].captionCues, [old[0], edited, old[2]])
        try p.replaceCaptions(assetID: p.assets[0].id, sourceStartTicks: 20,
                              sourceDurationTicks: 10, with: [])
        XCTAssertEqual(p.assets[0].captionCues, [old[0], old[2]])
    }

    func testMalformedCaptionsRejectedByProjectValidationAndEncode() {
        let valid = cue(10, 20)
        let duplicateID = CaptionCue(id: valid.id, startTicks: 40, durationTicks: 20, text: "same")
        let failures: [([CaptionCue], TimelineError)] = [
            ([cue(-1, 10)], .invalidRange),
            ([cue(1, 0)], .invalidRange),
            ([cue(Int64.max, 1)], .rangeOverflow),
            ([cue(599, 2)], .captionOutsideRange),
            ([cue(600, 1)], .captionOutsideRange),
            ([cue(1, 2, " \n\t")], .invalidCaptionText),
            ([cue(1, 2, "null\u{0}byte")], .invalidCaptionText),
            ([cue(1, 2, String(repeating: "🧠", count: 257))], .invalidCaptionText),
            ([valid, cue(1, 2)], .unsortedOrOverlappingCaptions),
            ([valid, cue(29, 2)], .unsortedOrOverlappingCaptions),
            ([valid, duplicateID], .duplicateCaptionID),
            (Array(repeating: valid, count: CaptionCue.maximumCountPerAsset + 1), .captionLimitExceeded),
        ]
        for (cues, error) in failures {
            let p = project(cues)
            XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, error) }
            XCTAssertThrowsError(try JSONEncoder().encode(p))
        }
        let maxText = cue(1, 2, String(repeating: "🧠", count: 256))
        XCTAssertNoThrow(try project([maxText]).validate())
        XCTAssertNoThrow(try project([cue(0, 1, "line 1\nline 2")], kind: .audio).validate())
        for captions in [[CaptionCue](), [valid]] {
            let image = project(captions, kind: .image)
            XCTAssertThrowsError(try image.validate()) { XCTAssertEqual($0 as? TimelineError, .captionsOnImage) }
        }
        XCTAssertNoThrow(try project(nil, kind: .image).validate())
    }

    func testInvalidReplacementLeavesProjectAndHistoryUnchanged() throws {
        let spanning = cue(100, 300)
        var p = project([spanning])
        let other = MediaAsset(filename: "other.m4a", kind: .audio, durationTicks: 600,
                               captionCues: [cue(20, 10)])
        p.assets.append(other)
        let baseline = p
        let id = p.assets[0].id
        let otherID = try XCTUnwrap(other.captionCues?.first?.id)
        let cases: [[CaptionCue]] = [
            [cue(199, 100)], [cue(200, 101)], [cue(300, 1)],
            [cue(200, 80), cue(260, 20)], [cue(280, 20), cue(220, 20)],
            [CaptionCue(id: spanning.id, startTicks: 210, durationTicks: 10, text: "duplicate preserved")],
            [CaptionCue(id: otherID, startTicks: 210, durationTicks: 10, text: "duplicate other asset")],
            [cue(200, 20, "")],
        ]
        for cues in cases {
            XCTAssertThrowsError(try p.replaceCaptions(assetID: id, sourceStartTicks: 200,
                sourceDurationTicks: 100, with: cues))
            XCTAssertEqual(p, baseline)
        }
        for (start, length): (Int64, Int64) in [(-1, 1), (200, 0), (Int64.max, 1), (550, 51)] {
            XCTAssertThrowsError(try p.replaceCaptions(assetID: id, sourceStartTicks: start,
                sourceDurationTicks: length, with: []))
            XCTAssertEqual(p, baseline)
        }
        XCTAssertThrowsError(try p.replaceCaptions(assetID: UUID(), sourceStartTicks: 0,
            sourceDurationTicks: 1, with: []))
        XCTAssertEqual(p, baseline)

        var history = try ProjectHistory(p)
        XCTAssertThrowsError(try history.edit {
            try $0.replaceCaptions(assetID: id, sourceStartTicks: 100, sourceDurationTicks: 20,
                                   with: [cue(101, 100)])
        })
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(history.current, baseline)
    }

    func testSplittingAtCountLimitIsAtomic() throws {
        // 4096 valid cues; clearing just one tick from the spanning first cue
        // would create a 4097th retained fragment.
        let maximum = CaptionCue.maximumCountPerAsset
        let cues = [cue(0, 3)] + (3..<(maximum + 2)).map { cue(Int64($0), 1) }
        XCTAssertEqual(cues.count, maximum)
        var p = project(cues, duration: Int64(maximum + 2))
        try p.validate()
        let old = p
        XCTAssertThrowsError(try p.replaceCaptions(assetID: p.assets[0].id,
            sourceStartTicks: 1, sourceDurationTicks: 1, with: [])) {
            XCTAssertEqual($0 as? TimelineError, .captionLimitExceeded)
        }
        XCTAssertEqual(p, old)
    }

    func testInt64MaximumEndpointDoesNotOverflow() throws {
        let old = cue(Int64.max - 100, 100)
        var p = project([old], duration: Int64.max)
        let id = p.assets[0].id
        try p.validate()
        let replacement = cue(Int64.max - 1, 1)
        try p.replaceCaptions(assetID: id, sourceStartTicks: Int64.max - 1,
                              sourceDurationTicks: 1, with: [replacement])
        var prefix = old; prefix.durationTicks = 99
        XCTAssertEqual(p.assets[0].captionCues, [prefix, replacement])
        try p.validate()
    }

    func testDecoderRejectsCorruptAndOversizeCaptionArrays() throws {
        let p = project([cue(10, 20)])
        let bytes = try JSONEncoder().encode(p)
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        var assets = try XCTUnwrap(raw["assets"] as? [[String: Any]])
        let rows = try XCTUnwrap(assets[0]["captionCues"] as? [[String: Any]])
        var bad = rows[0]
        bad["durationTicks"] = -1
        for array in [[bad], rows + rows, Array(repeating: rows[0], count: CaptionCue.maximumCountPerAsset + 1)] {
            assets[0]["captionCues"] = array
            raw["assets"] = assets
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self,
                from: JSONSerialization.data(withJSONObject: raw)))
        }
    }

    func testHistoryAndClipOperationsPreserveSingleSourceTranscript() throws {
        let old = cue(50, 200)
        let initial = project([old])
        let assetID = initial.assets[0].id, clipID = initial.clips[0].id
        let new = cue(100, 100, "reviewed")
        var history = try ProjectHistory(initial)
        try history.edit {
            try $0.replaceCaptions(assetID: assetID, sourceStartTicks: 100,
                                   sourceDurationTicks: 100, with: [new])
        }
        let updated = history.current
        try history.edit {
            _ = try $0.split(clipID: clipID, atTimelineTick: 150)
            _ = try $0.duplicate(clipID: clipID)
            try $0.reverse(clipID: clipID)
            try $0.trim(clipID: clipID, sourceStartTicks: 1, sourceDurationTicks: 148)
        }
        XCTAssertEqual(history.current.assets, updated.assets)
        XCTAssertEqual(history.current.clips.count, 3)
        XCTAssertTrue(history.current.clips.allSatisfy { $0.assetID == assetID })
        try history.current.validate()
        history.undo()
        XCTAssertEqual(history.current, updated)
        history.undo()
        XCTAssertEqual(history.current, initial)
        history.redo()
        XCTAssertEqual(history.current, updated)
    }

    func testCueIdentityIsUniqueAcrossAssets() throws {
        let shared = cue(0, 20)
        var p = project([shared])
        p.assets.append(MediaAsset(filename: "other.m4a", kind: .audio, durationTicks: 300,
                                   captionCues: [shared]))
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .duplicateCaptionID) }
    }
}
