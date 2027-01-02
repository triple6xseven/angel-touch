import Foundation
import XCTest
@testable import EditingCore

/// Cross-component regression: start with an actual legacy-shaped JSON
/// document, perform realistic editing transactions, persist/reopen after each
/// step, and compare complete Undo/Redo snapshots across independent sequences.
final class ProjectStabilityMatrixTests: XCTestCase {
    private func identifier(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "92000000-0000-0000-0000-%012llX", Int64(n)))!
    }

    private func legacy(seed: Int) throws -> ProjectDocument {
        let start = seed * 1000
        let video = identifier(start + 1), photo = identifier(start + 2), audio = identifier(start + 3)
        let assets: [[String: Any]] = [
            ["id": video.uuidString, "kind": "video", "filename": "old-video.mov", "durationTicks": 7200],
            ["id": photo.uuidString, "kind": "image", "filename": "old-image.png", "durationTicks": 1800],
            ["id": audio.uuidString, "kind": "audio", "filename": "old-recording.wav", "durationTicks": 7200]
        ]
        let clips: [[String: Any]] = [
            ["id": identifier(start + 10).uuidString, "assetID": video.uuidString, "sourceStartTicks": 120,
             "sourceDurationTicks": 1200, "timelineStartTicks": seed * 20, "track": 0, "reversed": false],
            ["id": identifier(start + 11).uuidString, "assetID": photo.uuidString, "sourceStartTicks": 0,
             "sourceDurationTicks": 600, "timelineStartTicks": 1500 + seed * 20, "track": 0, "reversed": false],
            ["id": identifier(start + 12).uuidString, "assetID": audio.uuidString, "sourceStartTicks": 60,
             "sourceDurationTicks": 2400, "timelineStartTicks": 0, "track": 1, "reversed": false]
        ]
        let json: [String: Any] = ["version": 1, "timescale": 600, "assets": assets, "clips": clips,
                                   "canvasWidth": 1080, "canvasHeight": 1920]
        return try JSONDecoder().decode(ProjectDocument.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func assertReopened(_ document: ProjectDocument, context: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(document)
        let reopened = try JSONDecoder().decode(ProjectDocument.self, from: bytes)
        XCTAssertEqual(reopened, document, context, file: file, line: line)
        XCTAssertEqual(try encoder.encode(reopened), bytes, context, file: file, line: line)
        let catalog = Set(reopened.assets.map(\.id))
        for sequence in reopened.sequences {
            let project = try reopened.project(sequenceID: sequence.id)
            try project.validate()
            let index = TimelinePresentationIndex(project)
            XCTAssertTrue(project.clips.allSatisfy { catalog.contains($0.assetID) }, context, file: file, line: line)
            XCTAssertEqual(Set(index.lanes.flatMap(\.entries).map(\.id)), Set(project.clips.map(\.id)),
                           context, file: file, line: line)
            for lane in index.lanes {
                XCTAssertTrue(zip(lane.entries, lane.entries.dropFirst()).allSatisfy {
                    $0.0.range.upperBound <= $0.1.range.lowerBound
                }, context, file: file, line: line)
            }
        }
    }

    func testCorruptedLegacyDraftsCannotReplaceHealthyProjectHistory() throws {
        let encoder = JSONEncoder()
        var rejected = 0
        for seed in 1...24 {
            let original = try legacy(seed: seed)
            var history = try ProjectDocumentHistory(original, capacity: 30)
            let first = original.activeSequenceID
            let second = identifier(seed * 1000 + 100)
            try history.edit { _ = try $0.duplicate(first, title: "Alt", newID: second) }
            let intact = history.current
            let firstProject = try intact.project(sequenceID: first)
            let bytes = try encoder.encode(firstProject)
            let healthy = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let mutations: [(inout [String: Any]) -> Void] = [
                { $0["timescale"] = 0 },
                { $0["version"] = 999 },
                { $0["canvasWidth"] = 0 },
                { value in
                    var clips = value["clips"] as! [[String: Any]]
                    clips[0]["assetID"] = self.identifier(999999).uuidString
                    value["clips"] = clips
                },
                { value in
                    var clips = value["clips"] as! [[String: Any]]
                    clips[1]["id"] = clips[0]["id"]
                    value["clips"] = clips
                },
                { value in
                    var clips = value["clips"] as! [[String: Any]]
                    clips[0]["timelineStartTicks"] = Int64.max
                    value["clips"] = clips
                },
                { value in
                    var assets = value["assets"] as! [[String: Any]]
                    assets[0]["filename"] = "../foreign.mov"
                    value["assets"] = assets
                },
                { value in
                    var assets = value["assets"] as! [[String: Any]]
                    assets[1]["id"] = assets[0]["id"]
                    value["assets"] = assets
                }
            ]
            for mutation in mutations {
                var invalid = healthy
                mutation(&invalid)
                let data = try JSONSerialization.data(withJSONObject: invalid)
                XCTAssertThrowsError(try history.edit { document in
                    let candidate = try JSONDecoder().decode(ProjectDocument.self, from: data)
                    try document.commitActive(candidate.activeProject, expectedSequenceID: second)
                })
                XCTAssertEqual(history.current, intact)
                XCTAssertTrue(history.canUndo)
                XCTAssertFalse(history.canRedo)
                rejected += 1
            }
            // The old first sequence's saved snapshot cannot be committed
            // under its stale identity after the user switched to the second.
            XCTAssertThrowsError(try history.edit {
                try $0.commitActive(firstProject, expectedSequenceID: first)
            })
            XCTAssertEqual(history.current, intact)
            try assertReopened(history.current, context: "corrupt neighbor rejected, seed \(seed)")
            history.undo()
            XCTAssertEqual(history.current, original)
            history.redo()
            var expected = intact
            try expected.select(first)
            XCTAssertEqual(history.current, expected)
        }
        XCTAssertEqual(rejected, 192)
    }

    func testLegacyMixedMediaEditSaveUndoRedoMatrix() throws {
        var count = 0
        for seed in 1...24 {
            let original = try legacy(seed: seed)
            var history = try ProjectDocumentHistory(original, capacity: 30)
            let first = original.activeSequenceID
            let second = identifier(seed * 1000 + 100)
            try history.edit { _ = try $0.duplicate(first, title: "Alt", newID: second) }
            try assertReopened(history.current, context: "seed \(seed): duplicate legacy")
            for step in 0..<18 {
                let active = step % 3 == 0 ? first : second
                let other = active == first ? second : first
                try history.select(active)
                let prior = history.current
                let untouched = try prior.project(sequenceID: other)
                var project = prior.activeProject
                // Choose stable clip identity and construct the next edit from
                // a fresh snapshot, not an earlier preview or index.
                let video = try XCTUnwrap(project.clips.first { clip in
                    project.assets.contains { $0.id == clip.assetID && $0.kind == .video }
                })
                let photo = try XCTUnwrap(project.clips.first { clip in
                    project.assets.contains { $0.id == clip.assetID && $0.kind == .image }
                })
                let audio = try XCTUnwrap(project.clips.first { clip in
                    project.assets.contains { $0.id == clip.assetID && $0.kind == .audio }
                })
                switch step % 6 {
                case 0:
                    try project.setPlaybackSpeed(clipID: video.id, speed: video.playbackSpeed == nil ? .double : nil)
                case 1:
                    // Direct trim the legal trailing edge exactly one grid
                    // step, no arbitrary UI rounding or source mutation.
                    let plan = try XCTUnwrap(DirectTrimPlan(project: project, clipID: photo.id, edge: .trailing))
                    let tick = plan.origin - plan.gridStep
                    XCTAssertTrue(plan.bounds.contains(tick))
                    try project.applyDirectTrim(plan, at: tick)
                case 2:
                    try project.setAudioEnvelope(clipID: audio.id, gainPercent: 70 + seed + step / 6, fadeInTicks: 20, fadeOutTicks: 40)
                case 3:
                    _ = try project.duplicate(clipID: photo.id, newID: identifier(seed * 1000 + 200 + step))
                case 4:
                    let plan = try XCTUnwrap(DirectMovePlan(project: project, clipID: audio.id))
                    let end = project.clips.filter { $0.track == audio.track && $0.id != audio.id }
                        .map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
                    let placement = try XCTUnwrap(plan.placement(start: end + Int64(seed * 30 + step), track: audio.track,
                                                                pointsPerTick: 1, magnet: false))
                    try project.applyDirectMove(plan, placement: placement)
                default:
                    let duplicates = project.clips.filter { $0.assetID == photo.assetID }
                    if let extra = duplicates.last, extra.id != photo.id { try project.delete(clipID: extra.id) }
                    else { _ = try project.duplicate(clipID: photo.id, newID: identifier(seed * 1000 + 200 + step)) }
                }
                try history.edit { try $0.commitActive(project, expectedSequenceID: active) }
                let after = history.current
                let context = "seed \(seed), step \(step)"
                XCTAssertNotEqual(after, prior, context)
                XCTAssertEqual(try after.project(sequenceID: other), untouched, context)
                XCTAssertEqual(after.assets, original.assets, context)
                try assertReopened(after, context: context + " persisted")
                history.undo()
                XCTAssertEqual(history.current, prior, context + " undo")
                try assertReopened(history.current, context: context + " undo persisted")
                history.redo()
                XCTAssertEqual(history.current, after, context + " redo")
                try assertReopened(history.current, context: context + " redo persisted")
                count += 1
            }
        }
        XCTAssertEqual(count, 432)
    }
}
