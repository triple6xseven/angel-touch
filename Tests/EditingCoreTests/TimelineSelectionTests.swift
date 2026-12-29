import Foundation
import XCTest
@testable import EditingCore

final class TimelineSelectionTests: XCTestCase {
    private func sample() -> Project {
        let asset = MediaAsset(filename: "movie.mov", kind: .video, durationTicks: 1_200)
        return Project(assets: [asset], clips: [
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 300),
            Clip(assetID: asset.id, sourceDurationTicks: 600, playbackSpeed: .double),
            Clip(assetID: asset.id, sourceDurationTicks: 300, timelineStartTicks: 90, track: 1)
        ])
    }

    func testRangePicksWholeClipsWithActualHalfOpenIntersection() throws {
        let p = sample()
        let ids = p.clips.map(\.id)
        var s = TimelineEditSession()
        s.reconcile(with: p)
        XCTAssertNil(TimelineRange(startTick: -1, endTick: 0))
        XCTAssertNil(TimelineRange(startTick: 200, endTick: 200))
        try s.markOut(at: 300)
        XCTAssertThrowsError(try s.markIn(at: 300))
        XCTAssertThrowsError(try s.markOut(at: 901))
        XCTAssertNil(s.range)
        try s.markIn(at: 90)
        XCTAssertEqual(s.range, TimelineRange(startTick: 90, endTick: 300))
        s.selectRange(in: p)
        XCTAssertTrue(s.isSelecting)
        XCTAssertEqual(s.selectedIDs, [ids[1], ids[2]])
        try s.markOut(at: 900)
        try s.markIn(at: 390)
        XCTAssertThrowsError(try s.markOut(at: 389))
        s.selectRange(in: p)
        XCTAssertEqual(s.selectedIDs, [ids[0]])
        s.selectTrack(0, in: p)
        XCTAssertEqual(s.selectedIDs, [ids[0], ids[1]])
        s.toggle(ids[1])
        XCTAssertEqual(s.selectedIDs, [ids[0]])
        s.clearRange()
        XCTAssertNil(s.inTick)
        XCTAssertNil(s.outTick)
        try s.markClip(p.clips[1])
        XCTAssertEqual(s.range, TimelineRange(startTick: 0, endTick: 300))
        XCTAssertThrowsError(try s.markClip(sample().clips[0]))
        XCTAssertEqual(s.range, TimelineRange(startTick: 0, endTick: 300))
    }

    func testSessionOnlyNotesEditingAndProjectSwitch() throws {
        let p = sample()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let baseline = try encoder.encode(p)
        var s = TimelineEditSession()
        s.reconcile(with: p)
        let end = try s.addMarker(at: 900, color: .gold, note: "End")
        let first = try s.addMarker(at: 0, color: .mint, note: "Склейка")
        XCTAssertEqual(s.markers.map(\.id), [first, end])
        try s.updateMarker(id: first, at: 480, color: .coral, note: "🎬")
        XCTAssertEqual(s.markers.first?.note, "🎬")
        XCTAssertEqual(s.markers.first?.tick, 480)
        XCTAssertEqual(s.markers.first?.color, .coral)
        XCTAssertThrowsError(try s.updateMarker(id: first, at: -1, color: .gold, note: "Bad"))
        XCTAssertThrowsError(try s.addMarker(at: 901, color: .gold, note: "Bad"))
        XCTAssertEqual(s.markers.count, 2)
        s.removeMarker(id: end)
        XCTAssertEqual(s.markers.map(\.id), [first])
        XCTAssertEqual(try encoder.encode(p), baseline)
        try s.markIn(at: 0)
        s.selectTrack(0, in: p)
        s.reconcile(with: sample())
        XCTAssertTrue(s.markers.isEmpty)
        XCTAssertNil(s.inTick)
        XCTAssertTrue(s.selectedIDs.isEmpty)
        XCTAssertFalse(s.isSelecting)
    }

    func testShorterTimelineDoesNotSeekOutsideProjectOrReselectMissingIDs() throws {
        var p = sample()
        var s = TimelineEditSession()
        s.reconcile(with: p)
        s.selectTrack(0, in: p)
        try s.markIn(at: 180)
        try s.markOut(at: 600)
        try s.addMarker(at: 500, color: .gold, note: "")
        p.clips.removeFirst()
        s.reconcile(with: p)
        XCTAssertEqual(s.selectedIDs, [p.clips[0].id])
        XCTAssertNil(s.outTick)
        XCTAssertTrue(s.markers.isEmpty)
        XCTAssertEqual(s.nudge(390, by: .max), 390)
        XCTAssertEqual(s.nudge(0, by: .min), 0)
        XCTAssertEqual(s.nudge(80, by: 1), 81)
    }

    func testSnapProximityPriorityToggleAndNudgeBypass() throws {
        let p = sample()
        var s = TimelineEditSession()
        s.reconcile(with: p)
        let cuts: [Int64] = [0, 90, 300, 390, 900]
        s.snapEnabled = true
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 450, tolerance: 5), 300)
        XCTAssertEqual(s.lastSnap?.kind, .cut)
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 294, tolerance: 5), 294)
        XCTAssertEqual(s.lastSnap?.kind, .playhead)
        let id = try s.addMarker(at: 290, color: .mint, note: "Cue")
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 300, tolerance: 5), 290)
        XCTAssertEqual(s.lastSnap?.kind, .marker(id))
        XCTAssertEqual(s.nudge(290, by: 1), 291)
        XCTAssertNil(s.lastSnap)
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 450, tolerance: 4), 295)
        XCTAssertNil(s.lastSnap)
        s.snapEnabled = false
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 294, tolerance: .max), 295)
        XCTAssertNil(s.lastSnap)
    }
}
