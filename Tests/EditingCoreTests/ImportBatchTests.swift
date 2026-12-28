import Foundation
import XCTest
@testable import EditingCore

final class ImportBatchTests: XCTestCase {
    private func asset(_ filename: String, _ kind: MediaAsset.Kind, _ ticks: Int64) -> MediaAsset {
        MediaAsset(filename: filename, kind: kind, durationTicks: ticks)
    }

    func testCommitUsesLatestLaneEndsWithoutReplacingConcurrentEdits() throws {
        let video = asset("old.mov", .video, 6000)
        let sound = asset("old.wav", .audio, 1200)
        let existing = Clip(assetID: video.id, sourceDurationTicks: 3000, timelineStartTicks: 900, track: 0)
        let audio = Clip(assetID: sound.id, sourceDurationTicks: 1200, timelineStartTicks: 600, track: 1)
        let latest = Project(assets: [video, sound], clips: [audio, existing], canvasWidth: 720, canvasHeight: 1280)
        let still = asset("new.png", .image, 1800)
        let music = asset("new.wav", .audio, 2400)
        let movie = asset("new.mov", .video, 720)
        let result = try ImportBatch.append([still, music, movie], to: latest)
        XCTAssertEqual(Array(result.project.clips.prefix(2)), latest.clips)
        XCTAssertEqual(result.project.canvasWidth, 720)
        XCTAssertEqual(result.project.canvasHeight, 1280)
        XCTAssertEqual(result.project.assets, latest.assets + [still, music, movie])
        let clips = Array(result.project.clips.suffix(3))
        XCTAssertEqual(clips.map(\.timelineStartTicks), [3900, 1800, 5700])
        XCTAssertEqual(clips.map(\.track), [0, 1, 0])
        XCTAssertEqual(clips.map(\.id), result.appended)
        XCTAssertNoThrow(try result.project.validate())
    }

    func testDuplicateAndInvalidBatchCannotPartiallyCommit() throws {
        let one = asset("old.mov", .video, 600)
        let original = Project(assets: [one])
        XCTAssertThrowsError(try ImportBatch.append([asset("ok.wav", .audio, 120), one], to: original))
        XCTAssertThrowsError(try ImportBatch.append([asset("invalid.mov", .video, 0)], to: original))
        XCTAssertEqual(original.assets, [one])
        XCTAssertTrue(original.clips.isEmpty)
    }

    func testOverflowAndBoundAreRejectedAndEmptyIsIdentity() throws {
        let x = asset("long.mov", .video, Int64.max - 1)
        let current = Project(assets: [x], clips: [
            Clip(assetID: x.id, sourceDurationTicks: x.durationTicks)
        ])
        XCTAssertThrowsError(try ImportBatch.append([asset("next.mov", .video, 2)], to: current)) {
            XCTAssertEqual($0 as? TimelineError, .rangeOverflow)
        }
        let tooMany = (0...ImportBatch.maximumCount).map { asset("clip-\($0).mov", .video, 600) }
        XCTAssertThrowsError(try ImportBatch.append(tooMany, to: Project()))
        let empty = try ImportBatch.append([], to: current)
        XCTAssertEqual(empty.project, current)
        XCTAssertTrue(empty.appended.isEmpty)
    }
}
