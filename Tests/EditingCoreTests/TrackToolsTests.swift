import Foundation
import XCTest
@testable import EditingCore

final class TrackToolsTests: XCTestCase {
    private func example() throws -> Project {
        let photo = MediaAsset(filename: "p.png", kind: .image, durationTicks: 1_800)
        let video = MediaAsset(filename: "v.mov", kind: .video, durationTicks: 2_400)
        let music = MediaAsset(filename: "a.wav", kind: .audio, durationTicks: 7_200)
        func shot(_ tick: Int64, track: Int = 0) -> Clip {
            Clip(assetID: photo.id, sourceStartTicks: 150, sourceDurationTicks: 600,
                 timelineStartTicks: tick, track: track)
        }
        let movie = Clip(assetID: video.id, sourceDurationTicks: 600, timelineStartTicks: 1_800)
        let audio = Clip(assetID: music.id, sourceDurationTicks: 4_000, timelineStartTicks: 90, track: 1)
        var stacked = shot(3_600)
        stacked.visualLayout = ClipVisualLayout(webcam: .full)
        var value = Project(assets: [photo, video, music],
                            clips: [shot(4_800), shot(300), shot(900), movie, stacked, shot(0, track: 2), audio])
        try value.setMotion(clipID: value.clips[2].id, preset: .punch)
        try value.setDip(into: value.clips[2].id, durationTicks: 240)
        return value
    }

    func testBatchSkipsOtherTracksStackedAndExistingMotion() throws {
        for pattern in SlideshowMotion.allCases {
            var value = try example()
            let original = value
            XCTAssertEqual(value.unanimatedPhotoCount(on: 0), 2)
            let target = try value.animatePhotos(on: 0, pattern: pattern)
            XCTAssertEqual(target, value.clips[1].id)
            XCTAssertEqual(value.unanimatedPhotoCount(on: 0), 0)
            XCTAssertEqual(value.clips[1].motion?.preset, pattern == .zoom ? .pushIn : .driftLeft)
            XCTAssertEqual(value.clips[0].motion?.preset, pattern == .zoom ? .pullOut : .driftRight)
            XCTAssertEqual(value.clips[1].motion?.sourceStartTicks, 150)
            XCTAssertEqual(value.clips[1].motion?.sourceEndTicks, 750)
            XCTAssertEqual(value.clips.dropFirst(2), original.clips.dropFirst(2))
            let once = value
            XCTAssertNil(try value.animatePhotos(on: 0, pattern: pattern))
            XCTAssertEqual(value, once)
        }
    }

    func testCompactOneLaneKeepsTransitionSourceMotionAndHistory() throws {
        let original = try example()
        var history = try ProjectHistory(original)
        XCTAssertTrue(original.containsGaps(on: 0))
        XCTAssertFalse(original.containsGaps(on: 2))
        XCTAssertFalse(original.containsGaps(on: 98))
        try history.edit { try $0.closeGaps(on: 0) }
        let compact = history.current
        XCTAssertEqual(compact.clips.map(\.timelineStartTicks), [2400, 0, 600, 1200, 1800, 0, 90])
        XCTAssertFalse(compact.containsGaps(on: 0))
        XCTAssertEqual(compact.transitions, original.transitions)
        XCTAssertEqual(try compact.transitionWindows().first?.cut, 600)
        XCTAssertEqual(compact.clips[2].motion, original.clips[2].motion)
        XCTAssertEqual(compact.clips.map(\.sourceStartTicks), original.clips.map(\.sourceStartTicks))
        try history.edit { try $0.closeGaps(on: 0) }
        history.undo()
        XCTAssertEqual(history.current, original)
        history.redo()
        XCTAssertEqual(history.current, compact)
    }

    func testInvalidTimelineIsNeverPartiallyRewritten() throws {
        var p = try example()
        p.clips[0].timelineStartTicks = .max
        let broken = p
        XCTAssertThrowsError(try p.closeGaps(on: 0))
        XCTAssertThrowsError(try p.animatePhotos(on: 0, pattern: .zoom))
        XCTAssertEqual(p, broken)
    }
}
