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

}
