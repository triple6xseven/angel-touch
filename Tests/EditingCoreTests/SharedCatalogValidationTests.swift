// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SharedCatalogValidationTests: XCTestCase {
    private func twoSequences(_ assets: [MediaAsset]) throws -> [String: Any] {
        let project = Project(assets: assets, clips: [Clip(assetID: assets[0].id, sourceDurationTicks: 60)])
        var document = try ProjectDocument(legacy: project)
        _ = try document.duplicate(document.activeSequenceID, title: "Second")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(document)) as? [String: Any])
    }

    private func decode(_ json: [String: Any]) throws -> ProjectDocument {
        try JSONDecoder().decode(ProjectDocument.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func changeTimeline(_ json: inout [String: Any], at index: Int,
                                _ update: (inout [String: Any]) -> Void) {
        var rows = json["sequences"] as! [[String: Any]]
        var timeline = rows[index]["timeline"] as! [String: Any]
        update(&timeline)
        rows[index]["timeline"] = timeline
        json["sequences"] = rows
    }

    func testInvalidSharedCatalogAndErrorPrecedence() throws {
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600,
                           captionCues: [.init(startTicks: 0, durationTicks: 60, text: "A")])
        let b = MediaAsset(filename: "b.mov", kind: .video, durationTicks: 600,
                           captionCues: [.init(startTicks: 0, durationTicks: 60, text: "B")])
        let base = try twoSequences([a, b])
        var json = base
        var media = json["assets"] as! [[String: Any]]
        media[1]["id"] = media[0]["id"]
        json["assets"] = media
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .duplicateAssetID) }
        var bad = json
        changeTimeline(&bad, at: 0) { $0["version"] = 99 }
        XCTAssertThrowsError(try decode(bad)) { XCTAssertEqual($0 as? TimelineError, .unsupportedFormat) }
        bad = json
        changeTimeline(&bad, at: 0) { $0["canvasWidth"] = 0 }
        XCTAssertThrowsError(try decode(bad)) { XCTAssertEqual($0 as? TimelineError, .invalidCanvas) }
        bad = json; bad["sequences"] = [[String: Any]]()
        XCTAssertThrowsError(try decode(bad)) { XCTAssertEqual($0 as? SequenceDocumentError, .capacity) }
        json = base
        media = json["assets"] as! [[String: Any]]
        media[1]["captionCues"] = media[0]["captionCues"] // second asset is unused
        json["assets"] = media
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .duplicateCaptionID) }
    }

    func testInactiveGraphAndDocumentIdentitiesStillValidated() throws {
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600)
        let base = try twoSequences([a])
        var rows = base["sequences"] as! [[String: Any]]
        var json = base
        json["activeSequenceID"] = rows[0]["id"]
        changeTimeline(&json, at: 1) { timeline in
            var clips = timeline["clips"] as! [[String: Any]]
            clips[0]["assetID"] = UUID().uuidString
            timeline["clips"] = clips
        }
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .missingAsset) }
        rows = json["sequences"] as! [[String: Any]]
        rows[1]["id"] = rows[0]["id"]; json["sequences"] = rows
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .missingAsset) }

        json = base
        rows = base["sequences"] as! [[String: Any]]
        let first = ((rows[0]["timeline"] as! [String: Any])["clips"] as! [[String: Any]])[0]["id"]
        changeTimeline(&json, at: 1) { timeline in
            var clips = timeline["clips"] as! [[String: Any]]
            clips[0]["id"] = first; timeline["clips"] = clips
        }
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? SequenceDocumentError, .duplicateClip) }
        changeTimeline(&json, at: 1) { $0["canvasHeight"] = 0 }
        XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .invalidCanvas) }
    }

    func testUnusedAssetsStillGovernEverySequenceVersion() throws {
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600)
        let photo = MediaAsset(filename: "long.png", kind: .image, durationTicks: 1801)
        let matte = MediaAsset(filename: "matte.mov", kind: .subjectMatte, durationTicks: 600)
        for (assets, required, old) in [
            ([a, photo], Project.extendedPhotoFormatVersion, Project.formatVersion),
            ([a, matte], Project.subjectMatteFormatVersion, Project.extendedPhotoFormatVersion)
        ] {
            let base = try twoSequences(assets)
            let rows = base["sequences"] as! [[String: Any]]
            XCTAssertEqual(rows.map { ($0["timeline"] as! [String: Any])["version"] as! Int }, [required, required])
            var json = base
            json["activeSequenceID"] = rows[0]["id"]
            changeTimeline(&json, at: 1) { $0["version"] = old }
            XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .unsupportedFormat) }
            let document = try decode(base)
            XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self, from: JSONEncoder().encode(document)), document)
        }
        for claimed in [Project.extendedPhotoFormatVersion, Project.subjectMatteFormatVersion] {
            var json = try twoSequences([a])
            changeTimeline(&json, at: 1) { $0["version"] = claimed }
            XCTAssertThrowsError(try decode(json)) { XCTAssertEqual($0 as? TimelineError, .unsupportedFormat) }
        }
    }

    func testNewCommitMustRevalidateCompleteMergedCatalog() throws {
        let cue = CaptionCue(startTicks: 0, durationTicks: 60, text: "Hidden")
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600, captionCues: [cue])
        let b = MediaAsset(filename: "b.mov", kind: .video, durationTicks: 600)
        var document = try ProjectDocument(legacy: Project(assets: [a, b]))
        _ = try document.duplicate(document.activeSequenceID, title: "Second")
        let before = document
        var changed = b; changed.captionCues = [cue]
        let partial = Project(assets: [changed], clips: [Clip(assetID: b.id, sourceDurationTicks: 60)])
        try partial.validate()
        XCTAssertThrowsError(try document.commitActive(partial, expectedSequenceID: document.activeSequenceID)) {
            XCTAssertEqual($0 as? TimelineError, .duplicateCaptionID)
        }
        XCTAssertEqual(document, before)
    }

    func testLegacyAndEnvelopeRetainMissingVersusEmptyCaptions() throws {
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600, captionCues: nil)
        let b = MediaAsset(filename: "b.mov", kind: .video, durationTicks: 600, captionCues: [])
        let project = Project(assets: [a, b])
        let legacy = try JSONEncoder().encode(project)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: legacy), project)
        let document = try JSONDecoder().decode(ProjectDocument.self, from: legacy)
        XCTAssertNil(document.assets[0].captionCues)
        XCTAssertEqual(document.assets[1].captionCues, [])
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self, from: JSONEncoder().encode(document)), document)
    }

    func testThirtyTwoSequencesShareOneLargeCatalog() throws {
        let assets = (0..<32).map { i in
            MediaAsset(filename: "asset-\(i).mov", kind: .video, durationTicks: 600,
                       captionCues: (0..<120).map { c in
                           CaptionCue(startTicks: Int64(c) * 2, durationTicks: 2, text: "Cue \(i)/\(c)")
                       })
        }
        var json = try twoSequences(assets)
        let template = (json["sequences"] as! [[String: Any]])[0]
        var rows = [[String: Any]]()
        for i in 0..<32 {
            var row = template; row["id"] = UUID().uuidString; row["title"] = "Sequence \(i)"
            var timeline = row["timeline"] as! [String: Any]
            var clips = timeline["clips"] as! [[String: Any]]
            clips[0]["id"] = UUID().uuidString
            timeline["clips"] = clips; row["timeline"] = timeline
            rows.append(row)
        }
        json["sequences"] = rows; json["activeSequenceID"] = rows[31]["id"]
        let loaded = try decode(json)
        XCTAssertEqual(loaded.sequences.count, 32)
        XCTAssertEqual(loaded.assets, assets)
        XCTAssertEqual(Set(loaded.sequences.flatMap(\.clips).map(\.id)).count, 32)
        try loaded.validate()
        let bytes = try JSONEncoder().encode(loaded)
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self, from: bytes), loaded)
        let out = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual((out["assets"] as? [[String: Any]])?.count, 32)
        for row in try XCTUnwrap(out["sequences"] as? [[String: Any]]) {
            XCTAssertNil((row["timeline"] as? [String: Any])?["assets"])
        }
    }
}
