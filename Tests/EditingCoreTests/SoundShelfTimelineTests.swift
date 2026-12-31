// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundShelfTimelineTests: XCTestCase {
    func testLibraryIsDiscoverableWithoutOverwritingAnOlderShortcut() throws {
        let shortcut = try TimelineShortcut("l", [])
        var layout = TimelineKeyboard()
        XCTAssertEqual(layout.command(for: shortcut), .soundLibrary)
        try layout.set(nil, for: .soundLibrary)
        try layout.set(shortcut, for: .addMarker)
        let saved = try layout.encoded()
        var restored = try TimelineKeyboard(saved: saved)
        XCTAssertNil(restored[.soundLibrary])
        XCTAssertEqual(restored[.addMarker], shortcut)
        XCTAssertThrowsError(try restored.set(shortcut, for: .soundLibrary))
        let replacement = try TimelineShortcut("l", .shift)
        try restored.set(replacement, for: .soundLibrary)
        XCTAssertEqual(try TimelineKeyboard(saved: restored.encoded())[.soundLibrary], replacement)
    }

    func testOneUndoPreservesTrimmedOriginalAndRedoRecoversTheSameImport() throws {
        let original = MediaAsset(filename: "one.wav", kind: .audio, durationTicks: 3_600)
        let clip = Clip(assetID: original.id, sourceStartTicks: 600, sourceDurationTicks: 1_200,
                        timelineStartTicks: 300, track: 1, playbackSpeed: .double)
        let project = Project(assets: [original], clips: [clip])
        var history = try ProjectHistory(project)
        let copy = MediaAsset(filename: "copy.wav", kind: .audio, durationTicks: 3_600)
        let next = try ImportBatch.append([copy], to: project)
        try history.edit { $0 = next.project }
        XCTAssertEqual(history.current.clips.first, clip)
        XCTAssertEqual(history.current.clips.last?.timelineStartTicks, 900)
        XCTAssertEqual(history.current.clips.last?.id, next.appended.first)
        XCTAssertEqual(history.current.clips.last?.assetID, copy.id)
        XCTAssertEqual(history.current.clips.last?.track, 1)
        XCTAssertEqual(history.current.clips.last?.timelineDurationTicks, 3_600)
        let after = history.current
        history.undo()
        XCTAssertEqual(history.current, project)
        XCTAssertFalse(history.canUndo)
        history.redo()
        XCTAssertEqual(history.current, after)
        XCTAssertFalse(history.canRedo)
    }
}
