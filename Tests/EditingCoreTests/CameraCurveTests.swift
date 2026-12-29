import Foundation
import XCTest
@testable import EditingCore

final class CameraCurveTests: XCTestCase {
    private func fixture() -> Project {
        let asset = MediaAsset(filename: "camera.mov", kind: .video, durationTicks: 3600)
        return Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceStartTicks: 120,
            sourceDurationTicks: 1800, timelineStartTicks: 40)])
    }
    private var curve: CameraCurve {
        CameraCurve(points: [
            .init(position: 0, zoom: 100, x: 0, y: 0),
            .init(position: 200, zoom: 160, x: 300, y: -300),
            .init(position: 550, zoom: 120, x: -100, y: 100),
            .init(position: 1000, zoom: 150, x: 0, y: 250)
        ])!
    }

    func testLegalInterpolatedPathAndSourceAnchorAcrossEdits() throws {
        var p = fixture()
        let id = p.clips[0].id
        try p.setCameraCurve(clipID: id, curve: curve)
        let path = try XCTUnwrap(MotionPath(clip: p.clips[0]))
        XCTAssertEqual(path.interiorCuts, [400, 1030])
        XCTAssertEqual(path.pose(elapsedTicks: 360), curve.points[1].pose)
        XCTAssertEqual(path.pose(elapsedTicks: 990), curve.points[2].pose)
        for t in stride(from: 0.0, through: 1800.0, by: 1.25) {
            let pose = path.pose(elapsedTicks: t)
            XCTAssertTrue((1...2.5).contains(pose.zoom))
            XCTAssertLessThanOrEqual(max(abs(pose.x), abs(pose.y)), (pose.zoom-1)/2+1e-12)
        }
        let tail = try p.split(clipID: id, atTimelineTick: 815)
        XCTAssertEqual(try XCTUnwrap(MotionPath(clip: p.clips[1])).pose(elapsedTicks: 0),
                       path.pose(elapsedTicks: 775))
        try p.trim(clipID: tail, sourceStartTicks: 1000, sourceDurationTicks: 500)
        XCTAssertEqual(try XCTUnwrap(MotionPath(clip: p.clips[1])).pose(elapsedTicks: 0),
                       path.pose(elapsedTicks: 880))
        try p.setCameraCurve(clipID: tail, curve: curve)
        XCTAssertEqual(p.clips[1].motion?.sourceStartTicks, 120)
        XCTAssertEqual(p.clips[1].motion?.sourceEndTicks, 1920)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testVelocityProjectionAndFractionalKnotBrackets() throws {
        var p = fixture()
        let id = p.clips[0].id
        let odd = try XCTUnwrap(CameraCurve(points: [.init(position: 0, zoom: 100, x: 0, y: 0),
            .init(position: 201, zoom: 200, x: 500, y: 0), .init(position: 1000, zoom: 100, x: 0, y: 0)]))
        try p.setCameraCurve(clipID: id, curve: odd)
        let original = try XCTUnwrap(MotionPath(clip: p.clips[0]))
        // Two source ticks per one output tick, key at source offset 361.
        p.clips[0].velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [
            try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300)),
            try XCTUnwrap(VelocityPiece(sourceTicks: 1200, timelineTicks: 2400))
        ]))
        try p.validate()
        let path = try XCTUnwrap(MotionPath(clip: p.clips[0]))
        XCTAssertEqual(path.interiorCuts, [220,221])
        XCTAssertEqual(path.pose(elapsedTicks: 180.5), odd.points[1].pose)
        XCTAssertEqual(path.pose(elapsedTicks: 400), original.pose(elapsedTicks: 650))
        // Interpolating native ramp endpoints gives the same pose at all
        // integer output ticks; actual rate span boundaries are also cuts.
        let boundaries = [Int64(40)] + path.interiorCuts + [340, 2740]
        for (a,b) in zip(boundaries,boundaries.dropFirst()) {
            let l = path.pose(elapsedTicks: Double(a-40)), r = path.pose(elapsedTicks: Double(b-40))
            for tick in a...b {
                let t = Double(tick-a)/Double(b-a)
                let pose = path.pose(elapsedTicks: Double(tick-40))
                XCTAssertEqual(pose.zoom, l.zoom+t*(r.zoom-l.zoom), accuracy: 1e-12)
                XCTAssertEqual(pose.x, l.x+t*(r.x-l.x), accuracy: 1e-12)
            }
        }
    }

    func testRejectInvalidPayloadsAndSubtickDuplicates() throws {
        XCTAssertNil(CameraCurve(points: [.init(position: 0, zoom: 100, x: 1, y: 0), .init(position: 1000, zoom: 250, x: 0, y: 0)]))
        XCTAssertNil(CameraCurve(points: [.init(position: 0, zoom: 100, x: 0, y: 0), .init(position: 1000, zoom: 150, x: Int.min, y: 0)]))
        var p = fixture()
        let id = p.clips[0].id
        XCTAssertThrowsError(try p.setMotion(clipID: id, preset: .custom))
        p.clips[0].motion = ClipMotion(preset: .pushIn, sourceStartTicks: 120, sourceEndTicks: 1920, curve: curve)
        XCTAssertThrowsError(try p.validate())
        p.clips[0].motion = ClipMotion(preset: .custom, sourceStartTicks: 120, sourceEndTicks: 1920)
        XCTAssertThrowsError(try p.validate())
        p.clips[0].motion = nil
        p.clips[0].sourceDurationTicks = 1
        let before = p
        XCTAssertThrowsError(try p.setCameraCurve(clipID: id, curve: curve))
        XCTAssertEqual(p, before)
    }

    func testEditingBoundsAndHistory() throws {
        var p = fixture()
        var history = try ProjectHistory(p)
        let edit = try XCTUnwrap(curve.replacing(at: 1, position: 200, zoom: 105, x: 300, y: -300))
        XCTAssertEqual(edit.points[1].x, 25); XCTAssertEqual(edit.points[1].y, -25)
        XCTAssertNil(edit.replacing(at: 1, position: 550, zoom: 105, x: 0, y: 0))
        XCTAssertNil(edit.removing(at: 0))
        let inserted = try XCTUnwrap(edit.inserting(position: 350))
        XCTAssertEqual(inserted.points.count, 5)
        XCTAssertEqual(inserted.removing(at: 2), edit)
        let id = p.clips[0].id
        try history.edit { try $0.setCameraCurve(clipID: id, curve: inserted) }
        history.undo()
        XCTAssertEqual(history.current, p)
        history.redo()
        try p.setCameraCurve(clipID: id, curve: inserted)
        XCTAssertEqual(history.current, p)
    }
}
