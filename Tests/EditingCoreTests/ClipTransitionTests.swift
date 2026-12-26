import XCTest
@testable import EditingCore

final class ClipTransitionTests: XCTestCase {
    func testDipPreservesTimelineDurationsAndRoundTrips() throws {
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 3600)
        let a = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        let b = Clip(assetID: asset.id, sourceStartTicks: 1800, sourceDurationTicks: 1800,
                     timelineStartTicks: 1800)
        var p = Project(assets: [asset], clips: [b, a])
        let oldData = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: oldData), p)
        XCTAssertEqual(try p.transitionWindows(), [])
        let original = p
        try p.setDip(into: b.id, durationTicks: 600)
        XCTAssertEqual(p.clips, original.clips)
        XCTAssertEqual(p.assets, original.assets)
        let window = try XCTUnwrap(p.transitionWindows().first)
        XCTAssertEqual(window.start, 1500)
        XCTAssertEqual(window.cut, 1800)
        XCTAssertEqual(window.end, 2100)
        XCTAssertEqual(window.opacity(at: 1500), 0)
        XCTAssertEqual(window.opacity(at: 1650), 0.5)
        XCTAssertEqual(window.opacity(at: 1800), 1)
        XCTAssertEqual(window.opacity(at: 1950), 0.5)
        XCTAssertEqual(window.opacity(at: 2101), 0)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
        history.redo(); XCTAssertEqual(history.current, p)
        _ = try p.split(clipID: a.id, atTimelineTick: 900)
        XCTAssertEqual(try p.transitionWindows(), [window])
        try p.delete(clipID: b.id)
        XCTAssertTrue(p.transitions.isEmpty)
        try p.validate()
    }

    func testRejectGapOverlapWrongTrackAndTooShort() throws {
        let asset = MediaAsset(filename: "image.png", kind: .image, durationTicks: 1800)
        let a = Clip(assetID: asset.id, sourceDurationTicks: 600)
        let b = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 600)
        let c = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1200)
        var p = Project(assets: [asset], clips: [a, b, c])
        try p.setDip(into: b.id, durationTicks: 1000)
        let before = p
        XCTAssertThrowsError(try p.setDip(into: c.id, durationTicks: 1000))
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.setDip(into: a.id, durationTicks: 100))
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 1202))
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 81))
        try p.trim(clipID: a.id, sourceStartTicks: 0, sourceDurationTicks: 500)
        XCTAssertTrue(p.transitions.isEmpty)
        XCTAssertThrowsError(try p.setDip(into: b.id, durationTicks: 80))
        try p.validate()
    }
}
