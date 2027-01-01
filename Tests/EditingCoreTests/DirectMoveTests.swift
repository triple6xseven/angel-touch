import XCTest
@testable import EditingCore

final class DirectMoveTests: XCTestCase {
    func testAcrossLaneMagnetKeepsSourceAndUnrelatedClipsFixed() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 5000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 100)
        let neighbor = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1500, track: 2)
        let other = Clip(assetID: media.id, sourceDurationTicks: 900, track: 1)
        let original = Project(assets: [media], clips: [clip, neighbor, other])
        let plan = try XCTUnwrap(DirectMovePlan(project: original, clipID: clip.id))
        let snap = try XCTUnwrap(plan.placement(start: 896, track: 2, pointsPerTick: 1))
        XCTAssertEqual(snap.start, 900); XCTAssertTrue(snap.magnet)
        let held = try XCTUnwrap(plan.placement(start: 889, track: 2, pointsPerTick: 1, held: snap))
        XCTAssertEqual(held, snap)
        XCTAssertNil(plan.placement(start: 1000, track: 2, pointsPerTick: 1))
        XCTAssertNil(plan.placement(start: 0, track: 3, pointsPerTick: 1))
        var p = original
        try p.applyDirectMove(plan, placement: snap)
        XCTAssertEqual(p.clips[0].track, 2)
        XCTAssertEqual(p.clips[0].timelineStartTicks, 900)
        XCTAssertEqual(p.clips[0].sourceStartTicks, 300)
        XCTAssertEqual(p.clips[0].sourceDurationTicks, 600)
        XCTAssertEqual(p.clips[1], neighbor); XCTAssertEqual(p.clips[2], other)
        XCTAssertThrowsError(try p.applyDirectMove(plan, placement: snap))
        var history = try ProjectHistory(original)
        try history.edit { $0 = p }
        history.undo(); XCTAssertEqual(history.current, original)
    }
    func testExactGapAdmissionAndOneMove() throws {
        let media=MediaAsset(filename:"source.mov",kind:.video,durationTicks:1000)
        let selected=Clip(assetID:media.id,sourceDurationTicks:100,timelineStartTicks:0,track:0)
        let leading=Clip(assetID:media.id,sourceDurationTicks:100,timelineStartTicks:0,track:1)
        let trailing=Clip(assetID:media.id,sourceDurationTicks:100,timelineStartTicks:200,track:1)
        let original=Project(assets:[media],clips:[selected,leading,trailing])
        let plan=try XCTUnwrap(DirectMovePlan(project:original,clipID:selected.id))
        let exact=try XCTUnwrap(plan.placement(inGap:100..<200,track:1))
        XCTAssertNil(plan.placement(inGap:101..<200,track:1))
        XCTAssertNil(plan.placement(inGap:100..<201,track:1))
        XCTAssertNil(plan.placement(inGap:0..<100,track:0))
        var p=original
        try p.applyDirectMove(plan,placement:exact)
        XCTAssertEqual(p.clips[0].track,1);XCTAssertEqual(p.clips[0].timelineStartTicks,100)
        XCTAssertEqual(Array(p.clips.dropFirst()),[leading,trailing])
        XCTAssertThrowsError(try p.applyDirectMove(plan,placement:exact))
        var bigger=original;bigger.clips[0].sourceDurationTicks=101
        XCTAssertNil(DirectMovePlan(project:bigger,clipID:selected.id)?.placement(inGap:100..<200,track:1))
    }

    func testMagnetAlignsBothEdgesAcrossTracksWithoutCollision() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 1000)
        let moving = Clip(assetID: media.id, sourceDurationTicks: 40, timelineStartTicks: 20)
        let reference = Clip(assetID: media.id, sourceDurationTicks: 60, timelineStartTicks: 100, track: 1)
        let blocker = Clip(assetID: media.id, sourceDurationTicks: 20, timelineStartTicks: 150)
        let original = Project(assets: [media], clips: [moving, reference, blocker])
        let plan = try XCTUnwrap(DirectMovePlan(project: original, clipID: moving.id))
        let leading = try XCTUnwrap(plan.placement(start: 97, track: 0, pointsPerTick: 1))
        XCTAssertEqual(leading.start, 100)
        XCTAssertTrue(leading.magnet)
        let trailing = try XCTUnwrap(plan.placement(start: 57, track: 0, pointsPerTick: 1))
        XCTAssertEqual(trailing.start, 60)
        XCTAssertTrue(trailing.magnet)
        XCTAssertEqual(plan.placement(start: 97, track: 0, pointsPerTick: 1, magnet: false)?.start, 97)
        let held = try XCTUnwrap(plan.placement(start: 91, track: 0, pointsPerTick: 1, held: leading))
        XCTAssertEqual(held, leading)
        // The global cut at 160 lies inside the obstacle, so it cannot win.
        XCTAssertNil(plan.placement(start: 160, track: 0, pointsPerTick: 1))
        var changed = original
        try changed.applyDirectMove(plan, placement: leading)
        XCTAssertEqual(changed.clips[0].timelineStartTicks, 100)
        XCTAssertEqual(Array(changed.clips.dropFirst()), [reference, blocker])
        var history = try ProjectHistory(original)
        try history.edit { $0 = changed }
        history.undo()
        XCTAssertEqual(history.current, original)
    }

    func testGlobalMagnetMatchesExhaustiveLegalCandidateSearch() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 1000)
        let moving = Clip(assetID: media.id, sourceDurationTicks: 11, timelineStartTicks: 0)
        let others = [
            Clip(assetID: media.id, sourceDurationTicks: 10, timelineStartTicks: 20),
            Clip(assetID: media.id, sourceDurationTicks: 9, timelineStartTicks: 37),
            Clip(assetID: media.id, sourceDurationTicks: 6, timelineStartTicks: 50),
            Clip(assetID: media.id, sourceDurationTicks: 32, timelineStartTicks: 10, track: 1),
            Clip(assetID: media.id, sourceDurationTicks: 18, timelineStartTicks: 45, track: 1),
            Clip(assetID: media.id, sourceDurationTicks: 14, timelineStartTicks: 28, track: 2)
        ]
        let p = Project(assets: [media], clips: [moving] + others)
        let plan = try XCTUnwrap(DirectMovePlan(project: p, clipID: moving.id))
        let cuts = others.flatMap { [$0.timelineStartTicks, $0.timelineStartTicks + $0.timelineDurationTicks] }
        let candidates = Set([Int64(0)] + cuts + cuts.filter { $0 >= 11 }.map { $0 - 11 })
        for track in plan.tracks {
            for raw in Int64(0)...85 {
                for scale in [0.25, 1.0, 3.0] {
                    func legal(_ tick: Int64) -> Bool {
                        !others.contains { $0.track == track && tick < $0.timelineStartTicks + $0.timelineDurationTicks
                            && tick + 11 > $0.timelineStartTicks }
                    }
                    let best = candidates.filter { legal($0) && Double(abs($0-raw))*scale <= 7 }
                        .min { (abs($0-raw), $0) < (abs($1-raw), $1) }
                    let result = plan.placement(start: raw, track: track, pointsPerTick: scale)
                    XCTAssertEqual(result?.start, best ?? (legal(raw) ? raw : nil), "track \(track), raw \(raw), scale \(scale)")
                    XCTAssertEqual(result?.magnet, best == nil ? (legal(raw) ? false : nil) : true)
                }
            }
        }
    }

    func testDenseGlobalCutsSkipBlockedIntervalsAndExtremeBounds() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 10_000)
        let moving = Clip(assetID: media.id, sourceDurationTicks: 10)
        let obstacle = Clip(assetID: media.id, sourceDurationTicks: 8_000, timelineStartTicks: 100)
        let points = (0..<4096).map { index in
            Clip(assetID: media.id, sourceDurationTicks: 1, timelineStartTicks: Int64(index)*2, track: 1)
        }
        let p = Project(assets: [media], clips: [moving, obstacle] + points)
        let plan = try XCTUnwrap(DirectMovePlan(project: p, clipID: moving.id))
        XCTAssertEqual(plan.placement(start: 4_000, track: 0, pointsPerTick: 0.001)?.start, 90)
        XCTAssertEqual(plan.placement(start: 4_100, track: 0, pointsPerTick: 0.001)?.start, 8_100)
        XCTAssertNil(plan.placement(start: 4_100, track: 0, pointsPerTick: 1))
        XCTAssertEqual(plan.placement(start: .max, track: 0, pointsPerTick: 1)?.start, Int64.max - 10)
        let invalid = DirectMovePlan.Placement(track: 0, start: .min, magnet: true)
        XCTAssertEqual(plan.placement(start: .max, track: 0, pointsPerTick: 1, held: invalid)?.start, Int64.max - 10)
    }

    func testFinalDragSampleReplacesStalePreviewAndRejectsIllegalDrop() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 1000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 40, timelineStartTicks: 100)
        let neighbor = Clip(assetID: media.id, sourceDurationTicks: 60, timelineStartTicks: 300, track: 1)
        let blocker = Clip(assetID: media.id, sourceDurationTicks: 100, timelineStartTicks: 450, track: 2)
        let project = Project(assets: [media], clips: [clip, neighbor, blocker])
        let plan = try XCTUnwrap(DirectMovePlan(project: project, clipID: clip.id))

        let preview = try XCTUnwrap(plan.placement(horizontalPoints: 150, verticalPoints: 50,
            pointsPerTick: 1, laneStride: 50, magnet: false))
        XCTAssertEqual(preview.track, 1)
        // The finger crosses a track boundary after the last changed callback.
        let release = try XCTUnwrap(plan.placement(horizontalPoints: 200, verticalPoints: 100,
            pointsPerTick: 1, laneStride: 50, magnet: false, held: preview))
        XCTAssertEqual(release.track, 2)
        XCTAssertEqual(release.start, 300)
        XCTAssertNotEqual(release, preview)
        XCTAssertNil(plan.placement(horizontalPoints: 400, verticalPoints: 100,
            pointsPerTick: 1, laneStride: 50, held: preview))
        XCTAssertNil(plan.placement(horizontalPoints: 200, verticalPoints: 150,
            pointsPerTick: 1, laneStride: 50, held: preview))
        var edited = project
        try edited.applyDirectMove(plan, placement: release)
        XCTAssertEqual(edited.clips[0].track, 2)
        XCTAssertEqual(edited.clips[0].timelineStartTicks, 300)
        XCTAssertEqual(Array(edited.clips.dropFirst()), [neighbor, blocker])
    }

    func testDragGeometryRejectsInvalidInputsAndStationaryHoldDoesNotSnap() throws {
        let media = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 1000)
        let moving = Clip(assetID: media.id, sourceDurationTicks: 40, timelineStartTicks: 96)
        let other = Clip(assetID: media.id, sourceDurationTicks: 50, timelineStartTicks: 100, track: 1)
        let plan = try XCTUnwrap(DirectMovePlan(project: Project(assets: [media], clips: [moving, other]), clipID: moving.id))
        XCTAssertEqual(plan.placement(start: 96, track: 0, pointsPerTick: 1)?.start, 100)
        let stationary = plan.placement(horizontalPoints: 0, verticalPoints: 0, pointsPerTick: 1, laneStride: 50)
        XCTAssertEqual(stationary?.start, 96)
        XCTAssertEqual(stationary?.magnet, false)
        XCTAssertNil(plan.placement(horizontalPoints: 0, verticalPoints: 0, pointsPerTick: 1, laneStride: 0))
        XCTAssertNil(plan.placement(horizontalPoints: 0, verticalPoints: .infinity, pointsPerTick: 1, laneStride: 50))
        XCTAssertNil(plan.placement(horizontalPoints: 0, verticalPoints: .greatestFiniteMagnitude, pointsPerTick: 1, laneStride: 0.1))
        XCTAssertNil(plan.placement(horizontalPoints: .nan, verticalPoints: 0, pointsPerTick: 1, laneStride: 50))
    }

}
