import XCTest
@testable import EditingCore

final class DirectTrimTests: XCTestCase {
    func testExtendIntoGapAndMagnetWithoutMovingNeighborOrAudio() throws {
        let media = MediaAsset(filename: "real.mov", kind: .video, durationTicks: 3000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 600)
        let next = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        let audio = Clip(assetID: media.id, sourceDurationTicks: 2400, track: 1)
        let original = Project(assets: [media], clips: [clip, next, audio])
        let plan = try XCTUnwrap(DirectTrimPlan(project: original, clipID: clip.id, edge: .trailing))
        XCTAssertEqual(plan.bounds, 601...1500)
        XCTAssertEqual(plan.resolve(proposed: 1494, pointsPerTick: 1).tick, 1500)
        XCTAssertEqual(plan.resolve(proposed: 1490, pointsPerTick: 1, held: 1500).tick, 1500)
        XCTAssertEqual(plan.resolve(proposed: 1487, pointsPerTick: 1, held: 1500).tick, 1487)
        XCTAssertEqual(plan.resolve(proposed: 1494, pointsPerTick: 1, magnet: false).tick, 1494)
        var p = original
        try p.applyDirectTrim(plan, at: 1500)
        XCTAssertEqual(p.clips[0].sourceDurationTicks, 900)
        XCTAssertEqual(p.clips[1], next)
        XCTAssertEqual(p.clips[2], audio)
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
        history.redo(); XCTAssertEqual(history.current, p)
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1400))
    }

    func testReverseAndLeadingAnchorExactlyOneTick() throws {
        let media = MediaAsset(filename: "reverse.mov", kind: .video, durationTicks: 3000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 200, sourceDurationTicks: 600,
                        timelineStartTicks: 500, reversed: true)
        var p = Project(assets: [media], clips: [clip])
        let lead = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .leading))
        try p.applyDirectTrim(lead, at: 501)
        XCTAssertEqual(p.clips[0].sourceStartTicks, 200)
        XCTAssertEqual(p.clips[0].sourceDurationTicks, 599)
        XCTAssertEqual(p.clips[0].timelineStartTicks + p.clips[0].timelineDurationTicks, 1100)
        let trail = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        try p.applyDirectTrim(trail, at: 1101)
        XCTAssertEqual(p.clips[0].sourceStartTicks, 199)
        XCTAssertEqual(p.clips[0].sourceStartTicks + p.clips[0].sourceDurationTicks, 799)
    }

    func testStaleNeighborNeverOverlapsAndIllegalRangeDoesNotMutate() throws {
        let media = MediaAsset(filename: "x.mov", kind: .video, durationTicks: 4000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 1000)
        let next = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        var p = Project(assets: [media], clips: [clip, next])
        let plan = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        let original = p
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1501))
        XCTAssertEqual(p, original)
        p.clips[1].timelineStartTicks = 1300
        let changed = p
        XCTAssertThrowsError(try p.applyDirectTrim(plan, at: 1200))
        XCTAssertEqual(p, changed)
    }

    func testSlowInputEventuallyMovesOneTickEvenAtFitAndHoldsNoHiddenRemainder() throws {
        let media = MediaAsset(filename: "x.mov", kind: .video, durationTicks: 9000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 4000, timelineStartTicks: 1000)
        let p = Project(assets: [media], clips: [clip])
        let plan = try XCTUnwrap(DirectTrimPlan(project: p, clipID: clip.id, edge: .trailing))
        var drag = PrecisionTrimDrag(origin: plan.origin, x: 0, time: 0)
        XCTAssertEqual(drag.update(x: 0.3, time: 0.1, pointsPerTick: 0.01, plan: plan, magnet: false), 5000)
        XCTAssertEqual(drag.update(x: 0.7, time: 0.2, pointsPerTick: 0.01, plan: plan, magnet: false), 5001)
        XCTAssertTrue(drag.fine)
        XCTAssertEqual(drag.update(x: 0.7, time: 0.3, pointsPerTick: 0.01, plan: plan, magnet: false), 5001)
    }
}
