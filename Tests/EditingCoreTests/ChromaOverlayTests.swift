// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class ChromaOverlayTests: XCTestCase {
    func testMatteLinearAndDecode() throws {
        let key = ChromaKeySettings.standard
        XCTAssertEqual(key.outputAlphaLinear(red: 0, green: 1, blue: 0), 0)
        XCTAssertEqual(key.outputAlphaLinear(red: 0.5, green: 0.5, blue: 0.5), 1)
        XCTAssertEqual(key.outputAlphaLinear(red: 1, green: 0, blue: 0), 1)
        XCTAssertEqual(key.outputAlphaLinear(red: 0, green: 0.001, blue: 0), 1)
        let edge = try XCTUnwrap(key.outputAlphaLinear(red: 0.10, green: 0.25, blue: 0.10))
        XCTAssertGreaterThan(edge, 0)
        XCTAssertLessThan(edge, 1)
        let half = try XCTUnwrap(key.outputAlphaLinear(red: 0.10, green: 0.25, blue: 0.10, alpha: 0.5))
        XCTAssertEqual(half, edge * 0.5, accuracy: 1e-12)
        XCTAssertNil(key.outputAlphaLinear(red: .infinity, green: 0, blue: 0))
        XCTAssertEqual(try JSONDecoder().decode(ChromaKeySettings.self, from: JSONEncoder().encode(key)), key)
        XCTAssertThrowsError(try JSONDecoder().decode(ChromaKeySettings.self,
            from: Data(#"{"lowDominance":0.5,"highDominance":0.1,"shadowFloor":0.1}"#.utf8)))
    }

    func testOverlayAndKeyAreSingleUndoableNonDestructiveEdits() throws {
        let backdrop = MediaAsset(filename: "background.png", kind: .image, durationTicks: 1_800)
        let video = MediaAsset(filename: "foreground.mov", kind: .video, durationTicks: 1_200)
        let base = Clip(assetID: backdrop.id, sourceDurationTicks: 1_800)
        let foreground = Clip(assetID: video.id, sourceDurationTicks: 1_200, timelineStartTicks: 1_800)
        let project = Project(assets: [backdrop, video], clips: [base, foreground])
        var history = try ProjectHistory(project)
        try history.edit {
            try $0.moveVisualToOverlay(clipID: foreground.id, at: 300)
            try $0.setChromaKey(clipID: foreground.id, settings: .standard)
        }
        let out = try XCTUnwrap(history.current.clips.first { $0.id == foreground.id })
        XCTAssertEqual(out.track, 2)
        XCTAssertEqual(out.timelineStartTicks, 300)
        XCTAssertEqual(out.sourceDurationTicks, 1_200)
        XCTAssertEqual(out.assetID, foreground.assetID)
        XCTAssertEqual(history.current.assets, project.assets)
        XCTAssertEqual(history.current.clips.count, 2)
        XCTAssertEqual(out.chromaKey, ChromaKeySettings.standard)
        var split = history.current
        let right = try split.split(clipID: out.id, atTimelineTick: 600)
        XCTAssertEqual(split.clips.first { $0.id == right }?.chromaKey, ChromaKeySettings.standard)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(split)), split)
        XCTAssertThrowsError(try split.reverse(clipID: right))
        history.undo()
        XCTAssertEqual(history.current, project)
        history.redo()
        XCTAssertEqual(history.current.clips.first { $0.id == out.id }, out)
    }

    func testOverlayChoosesFreeLaneAndRejectsAudioOrOverflow() throws {
        let picture = MediaAsset(filename: "picture.png", kind: .image, durationTicks: 600)
        let sound = MediaAsset(filename: "sound.wav", kind: .audio, durationTicks: 600)
        let moving = Clip(assetID: picture.id, sourceDurationTicks: 600)
        let blocker = Clip(assetID: picture.id, sourceDurationTicks: 600, track: 2)
        let audio = Clip(assetID: sound.id, sourceDurationTicks: 600, track: 1)
        var project = Project(assets: [picture, sound], clips: [moving, blocker, audio])
        try project.moveVisualToOverlay(clipID: moving.id, at: 0)
        XCTAssertEqual(project.clips.first { $0.id == moving.id }?.track, 3)
        let before = project
        XCTAssertThrowsError(try project.moveVisualToOverlay(clipID: audio.id, at: 0))
        XCTAssertThrowsError(try project.moveVisualToOverlay(clipID: moving.id, at: Int64.max))
        XCTAssertThrowsError(try project.setChromaKey(clipID: audio.id, settings: .standard))
        XCTAssertEqual(project, before)
    }
}
