import XCTest
@testable import EditingCore

final class TimelineEditsTests: XCTestCase {
    func testReorderUnequalClipsPreservesPairGapOtherLanesAndUndo() throws {
        let media = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 10_000)
        let a = Clip(assetID: media.id, sourceStartTicks: 200, sourceDurationTicks: 600, timelineStartTicks: 100)
        let b = Clip(assetID: media.id, sourceStartTicks: 900, sourceDurationTicks: 1200, timelineStartTicks: 820)
        let c = Clip(assetID: media.id, sourceDurationTicks: 900, timelineStartTicks: 2300)
        let soundtrack = Clip(assetID: media.id, sourceDurationTicks: 4000, track: 1)
        let original = Project(assets: [media], clips: [b, soundtrack, c, a])
        var p = original
        XCTAssertTrue(try p.moveClip(b.id, direction: .earlier))
        func find(_ id: UUID) throws -> Clip { try XCTUnwrap(p.clips.first { $0.id == id }) }
        XCTAssertEqual(try find(b.id).timelineStartTicks, 100)
        XCTAssertEqual(try find(a.id).timelineStartTicks, 1420)
        XCTAssertEqual(try find(b.id).sourceStartTicks, 900)
        XCTAssertEqual(try find(a.id).sourceDurationTicks, 600)
        XCTAssertEqual(try find(c.id), c)
        XCTAssertEqual(try find(soundtrack.id), soundtrack)
        XCTAssertFalse(try p.moveClip(b.id, direction: .earlier))
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
        history.redo(); XCTAssertEqual(history.current, p)
        XCTAssertTrue(try p.moveClip(b.id, direction: .later))
        XCTAssertEqual(p, original)
    }

    func testRippleDeleteAndRecoverTrimmedSourceWithoutMovingOtherTrack() throws {
        let media = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 6000)
        let a = Clip(assetID: media.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 100)
        let b = Clip(assetID: media.id, sourceDurationTicks: 900, timelineStartTicks: 800)
        let c = Clip(assetID: media.id, sourceDurationTicks: 800, timelineStartTicks: 1900)
        let soundtrack = Clip(assetID: media.id, sourceDurationTicks: 4000, track: 1)
        var p = Project(assets: [media], clips: [c, a, soundtrack, b])
        try p.rippleTrim(clipID: a.id, sourceStartTicks: 0, sourceDurationTicks: 1200)
        XCTAssertEqual(p.clips.first { $0.id == a.id }?.timelineStartTicks, 100)
        XCTAssertEqual(p.clips.first { $0.id == b.id }?.timelineStartTicks, 1400)
        XCTAssertEqual(p.clips.first { $0.id == c.id }?.timelineStartTicks, 2500)
        XCTAssertEqual(p.clips.first { $0.id == soundtrack.id }, soundtrack)
        try p.rippleDelete(clipID: b.id)
        XCTAssertFalse(p.clips.contains { $0.id == b.id })
        XCTAssertEqual(p.clips.first { $0.id == c.id }?.timelineStartTicks, 1600)
        let saved = p
        XCTAssertThrowsError(try p.rippleTrim(clipID: a.id, sourceStartTicks: 5000, sourceDurationTicks: 3000))
        XCTAssertEqual(p, saved)
        try p.validate()
    }

    func testExtendedStillDurationIndependentOfAnotherInstanceAndVersioned() throws {
        let photo = MediaAsset(filename: "photo.png", kind: .image, durationTicks: 1800)
        let a = Clip(assetID: photo.id, sourceDurationTicks: 1800)
        let b = Clip(assetID: photo.id, sourceDurationTicks: 1800, timelineStartTicks: 1800)
        let c = Clip(assetID: photo.id, sourceDurationTicks: 1800, track: 2)
        var p = Project(assets: [photo], clips: [a, b, c])
        let old = p
        try p.setPhotoDuration(clipID: a.id, durationTicks: 4800)
        XCTAssertEqual(p.clips.first { $0.id == a.id }?.sourceDurationTicks, 4800)
        XCTAssertEqual(p.clips.first { $0.id == b.id }?.timelineStartTicks, 4800)
        XCTAssertEqual(p.clips.first { $0.id == b.id }?.sourceDurationTicks, 1800)
        XCTAssertEqual(p.clips.first { $0.id == c.id }, c)
        XCTAssertEqual(p.assets.first?.durationTicks, 4800)
        let data = try JSONEncoder().encode(p)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 3)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: data), p)
        var history = try ProjectHistory(old)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, old)
        let saved = p
        XCTAssertThrowsError(try p.setPhotoDuration(clipID: a.id, durationTicks: 50_000))
        XCTAssertEqual(p, saved)
    }

    func testExtendedStillRoundTripPreservesExistingGradeAndKey() throws {
        let photo = MediaAsset(filename: "photo.png", kind: .image, durationTicks: 1800)
        let grade = try XCTUnwrap(ClipColorGrade(exposureQuarterStops: 4, contrastPercent: 110,
                                               saturationPercent: 90, warmthPercent: 5))
        let clip = Clip(assetID: photo.id, sourceDurationTicks: 1800,
                        colorGrade: grade, chromaKey: .standard)
        var p = Project(assets: [photo], clips: [clip])
        let oldBytes = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: oldBytes), p)
        try p.setPhotoDuration(clipID: clip.id, durationTicks: 4200)
        let bytes = try JSONEncoder().encode(p)
        let reopened = try JSONDecoder().decode(Project.self, from: bytes)
        XCTAssertEqual(reopened, p)
        XCTAssertEqual(reopened.clips.first?.colorGrade, grade)
        XCTAssertEqual(reopened.clips.first?.chromaKey, .standard)
        var mislabeled = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        mislabeled["version"] = 1
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,
            from: JSONSerialization.data(withJSONObject: mislabeled)))
    }

    func testRippleOverflowAtomicAndTransitionInvalidation() throws {
        let media = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 9000)
        let a = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: Int64.max - 1800)
        let b = Clip(assetID: media.id, sourceDurationTicks: 1200, timelineStartTicks: Int64.max - 1200)
        var p = Project(assets: [media], clips: [a, b])
        try p.setDip(into: b.id, durationTicks: 100)
        let before = p
        XCTAssertThrowsError(try p.rippleTrim(clipID: a.id, sourceStartTicks: 0, sourceDurationTicks: 3000))
        XCTAssertEqual(p, before)
        XCTAssertTrue(try p.moveClip(b.id, direction: .earlier))
        XCTAssertTrue(p.transitions.isEmpty)
        try p.validate()
    }
}
