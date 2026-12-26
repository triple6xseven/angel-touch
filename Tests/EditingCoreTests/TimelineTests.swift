import Foundation
import XCTest
@testable import EditingCore

final class TimelineTests: XCTestCase {
    private func fixture(reversed: Bool = false) -> (Project, Clip) {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 150)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 20, sourceDurationTicks: 90,
                        timelineStartTicks: 10, reversed: reversed)
        return (Project(assets: [asset], clips: [clip]), clip)
    }

    /// The source tick shown at an absolute time is a strong oracle for reverse splits.
    private func samples(_ clips: [Clip]) -> [Int64: Int64] {
        var result: [Int64: Int64] = [:]
        for c in clips {
            for i in 0..<c.sourceDurationTicks {
                result[c.timelineStartTicks + i] = c.sourceStartTicks + (c.reversed ? c.sourceDurationTicks - 1 - i : i)
            }
        }
        return result
    }

    func testEveryInteriorSplitPreservesEverySourceTickInBothDirections() throws {
        for reversed in [false, true] {
            let (initial, clip) = fixture(reversed: reversed)
            let expected = samples(initial.clips)
            for t in Int64(11)..<100 {
                var p = initial
                let returned = try p.split(clipID: clip.id, atTimelineTick: t)
                try p.validate()
                XCTAssertEqual(p.clips.map(\.id), [clip.id, returned])
                XCTAssertEqual(samples(p.clips), expected)
                XCTAssertEqual(p.assets, initial.assets)
            }
        }
    }

    func testRejectsEndCutsAndDuplicateIdentityAtomically() {
        var (p, clip) = fixture()
        let original = p
        for t in [Int64.min, 9, 10, 100, 101, Int64.max] {
            XCTAssertThrowsError(try p.split(clipID: clip.id, atTimelineTick: t)) {
                XCTAssertEqual($0 as? TimelineError, .splitOutsideClip)
            }
            XCTAssertEqual(p, original)
        }
        XCTAssertThrowsError(try p.split(clipID: clip.id, atTimelineTick: 50, newID: clip.id))
        XCTAssertThrowsError(try p.duplicate(clipID: clip.id, newID: clip.id))
        XCTAssertEqual(p, original)
    }

    func testTrimKeepsRetainedSourceAtSameTimelineTicks() throws {
        for reversed in [false, true] {
            var (p, clip) = fixture(reversed: reversed)
            let expected = samples(p.clips).filter { $0.value >= 25 && $0.value < 60 }
            try p.trim(clipID: clip.id, sourceStartTicks: 25, sourceDurationTicks: 35)
            XCTAssertEqual(samples(p.clips), expected)
            XCTAssertEqual(p.clips[0].timelineStartTicks, reversed ? 60 : 15)
            try p.validate()
        }
    }

    func testInvalidTrimAndInvalidSourceDoNotMutate() {
        var (p, clip) = fixture()
        let original = p
        for (start, length): (Int64, Int64) in [(0, 30), (100, 11), (20, 0), (Int64.max, 1)] {
            XCTAssertThrowsError(try p.trim(clipID: clip.id, sourceStartTicks: start, sourceDurationTicks: length))
            XCTAssertEqual(p, original)
        }
        XCTAssertThrowsError(try p.delete(clipID: UUID())) {
            XCTAssertEqual($0 as? TimelineError, .missingClip)
        }
        XCTAssertEqual(p, original)
    }

    func testDuplicateUsesEndOfSelectedTrackAndKeepsSourceReference() throws {
        var (p, clip) = fixture(reversed: true)
        let later = Clip(assetID: clip.assetID, sourceDurationTicks: 10, timelineStartTicks: 200)
        let overlay = Clip(assetID: clip.assetID, sourceDurationTicks: 10, timelineStartTicks: 900, track: 1)
        p.clips.insert(later, at: 0)
        p.clips.append(overlay)
        let id = try p.duplicate(clipID: clip.id)
        let copy = try XCTUnwrap(p.clips.first { $0.id == id })
        XCTAssertEqual(copy.timelineStartTicks, 210)
        XCTAssertEqual(copy.sourceDurationTicks, 90)
        XCTAssertEqual(copy.assetID, clip.assetID)
        XCTAssertTrue(copy.reversed)
        try p.delete(clipID: clip.id)
        XCTAssertEqual(p.assets.count, 1)
        XCTAssertTrue(p.clips.contains(copy))
        try p.validate()
    }

    func testReverseTwiceIsIdentity() throws {
        var (p, clip) = fixture()
        let original = p
        try p.reverse(clipID: clip.id)
        XCTAssertEqual(samples(p.clips)[10], 109)
        try p.reverse(clipID: clip.id)
        XCTAssertEqual(p, original)
    }

    func testTouchingIntervalsAllowedOverlapOnlyAcrossTracks() throws {
        var (p, clip) = fixture()
        p.clips.append(Clip(assetID: clip.assetID, sourceDurationTicks: 10, timelineStartTicks: 100))
        try p.validate()
        p.clips[1].timelineStartTicks = 99
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .overlappingClips) }
        p.clips[1].track = 1
        try p.validate()
    }

    func testTimeBoundsCheckedAndNoDuplicateOverflow() throws {
        var (p, clip) = fixture()
        p.clips[0].timelineStartTicks = Int64.max - 90
        try p.validate()
        let unchanged = p
        XCTAssertThrowsError(try p.duplicate(clipID: clip.id)) { XCTAssertEqual($0 as? TimelineError, .rangeOverflow) }
        XCTAssertEqual(p, unchanged)
        p.clips[0].timelineStartTicks += 1
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .rangeOverflow) }
        p.clips[0].timelineStartTicks = 0
        p.clips[0].sourceStartTicks = Int64.max
        XCTAssertThrowsError(try p.validate()) { XCTAssertEqual($0 as? TimelineError, .rangeOverflow) }
    }

    func testProjectValidationRejectsInvalidReferencesGeometryAndAssetNames() {
        let (p, _) = fixture()
        for mutation: (inout Project) -> Void in [
            { $0.canvasHeight = 0 }, { let first = $0.assets[0]; $0.assets.append(first) },
            { $0.clips[0].assetID = UUID() }, { $0.clips[0].track = -1 },
            { $0.clips[0].sourceDurationTicks = 150 }, { $0.clips[0].timelineStartTicks = -1 },
            { $0.assets[0].filename = "../clip.mov" }, { $0.assets[0].filename = "" },
            { $0.assets[0].durationTicks = 0 }, { let first = $0.clips[0]; $0.clips.append(first) }
        ] {
            var broken = p
            mutation(&broken)
            XCTAssertThrowsError(try broken.validate())
            XCTAssertThrowsError(try JSONEncoder().encode(broken))
        }
    }

    func testPersistenceRoundTripAndInvalidDecodedVersionOrReference() throws {
        let (p, _) = fixture(reversed: true)
        let data = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: data), p)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (key, value): (String, Any) in [("timescale", 0), ("version", 2), ("assets", [])] {
            var tampered = raw
            tampered[key] = value
            let bytes = try JSONSerialization.data(withJSONObject: tampered)
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: bytes))
        }
    }

    func testAtomicHistoryBranchingBoundAndNoOps() throws {
        let (p, clip) = fixture()
        var history = try ProjectHistory(p, capacity: 1)
        try history.edit { try $0.reverse(clipID: clip.id) }
        let reversed = history.current
        try history.edit { _ = try $0.duplicate(clipID: clip.id) }
        history.undo()
        XCTAssertEqual(history.current, reversed)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.canRedo)
        try history.edit { _ in }
        XCTAssertTrue(history.canRedo)
        XCTAssertThrowsError(try history.edit { $0.canvasWidth = 0 })
        XCTAssertEqual(history.current, reversed)
        XCTAssertTrue(history.canRedo)
        history.redo()
        XCTAssertEqual(history.current.clips.count, 2)
        history.undo()
        try history.edit { try $0.delete(clipID: clip.id) }
        XCTAssertFalse(history.canRedo)
        XCTAssertTrue(history.current.clips.isEmpty)
    }

    func testSingleTickAndZeroUndoCapacity() throws {
        var (p, clip) = fixture()
        try p.trim(clipID: clip.id, sourceStartTicks: 20, sourceDurationTicks: 1)
        var history = try ProjectHistory(p, capacity: 0)
        try history.edit { try $0.reverse(clipID: clip.id) }
        history.undo()
        XCTAssertTrue(history.current.clips[0].reversed)
        XCTAssertFalse(history.canUndo)
        XCTAssertThrowsError(try p.split(clipID: clip.id, atTimelineTick: 10))
    }
}
