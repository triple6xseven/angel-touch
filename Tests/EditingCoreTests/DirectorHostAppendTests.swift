// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorHostAppendTests: XCTestCase {
    func testAppendsAfterAllLanesAndPreservesHistoryAndExactIDs() throws {
        let movie = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12600)
        let audio = MediaAsset(filename: "owned.wav", kind: .audio, durationTicks: 24000)
        let original = Clip(assetID: movie.id, sourceStartTicks: 3000, sourceDurationTicks: 6000, timelineStartTicks: 18000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 24000, timelineStartTicks: 6000, track: 1)
        let base = Project(assets: [movie, audio], clips: [original, bed])
        let a = Clip(assetID: movie.id, sourceStartTicks: 3600, sourceDurationTicks: 1200)
        let b = Clip(assetID: movie.id, sourceStartTicks: 5400, sourceDurationTicks: 600, timelineStartTicks: 1200)
        let reviewed = Project(assets: [movie], clips: [a, b])
        let candidate = try DirectorHostAppend.appending(reviewed, to: base)
        XCTAssertEqual(candidate.assets, base.assets)
        XCTAssertEqual(Array(candidate.clips.prefix(2)), base.clips)
        XCTAssertEqual(candidate.clips.suffix(2).map(\.id), [a.id, b.id])
        XCTAssertEqual(candidate.clips.suffix(2).map(\.timelineStartTicks), [30000, 31200])
        XCTAssertEqual(candidate.clips.suffix(2).map(\.sourceStartTicks), [3600, 5400])
        XCTAssertEqual(original.timeMap?.timelineBoundary(atSourceTick: 3600), 18600)
        var history = try ProjectHistory(base)
        try history.edit { $0 = candidate }
        XCTAssertEqual(history.current, candidate)
        XCTAssertTrue(history.canUndo)
        history.undo()
        XCTAssertEqual(history.current, base)
        XCTAssertFalse(history.canUndo)
        history.redo()
        XCTAssertEqual(history.current, candidate)
    }

    func testDocumentAppendRejectsInactiveIDAndPreservesSequenceAndUndo() throws {
        let movie = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 6000)
        let a = Clip(assetID: movie.id, sourceDurationTicks: 1200)
        var doc = try ProjectDocument(legacy: Project(assets: [movie], clips: [a]))
        let active = doc.activeSequenceID
        let other = try doc.duplicate(active, title: "Alternative")
        var alternate = doc.activeProject
        alternate.clips[0].visualLayout = try XCTUnwrap(ClipVisualLayout(webcam: .full, extraWindows: [.full, .full]))
        try doc.commitActive(alternate, expectedSequenceID: other)
        try doc.select(active)
        let collision = Project(assets: [movie], clips: [alternate.clips[0]])
        // Old active-only append cannot see IDs in the other sequence.
        XCTAssertNoThrow(try DirectorHostAppend.appending(collision, to: doc.activeProject))
        XCTAssertThrowsError(try DirectorHostAppend.appending(collision, to: doc, reviewedBase: doc)) {
            XCTAssertEqual($0 as? SequenceDocumentError, .duplicateClip)
        }
        let fresh = Clip(assetID: movie.id, sourceStartTicks: 300, sourceDurationTicks: 600)
        let proposal = Project(assets: [movie], clips: [fresh])
        var changed = doc
        try changed.rename(other, title: "Edited")
        XCTAssertThrowsError(try DirectorHostAppend.appending(proposal, to: changed, reviewedBase: doc))
        let candidate = try DirectorHostAppend.appending(proposal, to: doc, reviewedBase: doc)
        XCTAssertEqual(try candidate.project(sequenceID: other), alternate)
        XCTAssertEqual(candidate.assets, doc.assets)
        XCTAssertEqual(candidate.activeProject.clips.last?.id, fresh.id)
        var history = try ProjectDocumentHistory(doc)
        try history.edit { $0 = candidate }
        XCTAssertEqual(history.current, candidate)
        history.undo()
        XCTAssertEqual(history.current, doc)
        XCTAssertFalse(history.canUndo)
        history.redo()
        XCTAssertEqual(history.current, candidate)
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self, from: JSONEncoder().encode(candidate)), candidate)
    }

    func testRejectsDuplicateIDsChangedSourceAndCanvas() throws {
        let movie = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 6000)
        let original = Clip(assetID: movie.id, sourceDurationTicks: 6000)
        let base = Project(assets: [movie], clips: [original])
        XCTAssertThrowsError(try DirectorHostAppend.appending(base, to: base))
        var changed = movie; changed.filename = "other.mov"
        let clip = Clip(assetID: movie.id, sourceDurationTicks: 600)
        XCTAssertThrowsError(try DirectorHostAppend.appending(Project(assets: [changed], clips: [clip]), to: base))
        XCTAssertThrowsError(try DirectorHostAppend.appending(Project(assets: [movie], clips: [clip], canvasWidth: 320, canvasHeight: 180), to: base))
        XCTAssertThrowsError(try DirectorHostAppend.appending(Project(), to: base))
    }
}
