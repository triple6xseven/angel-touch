import Foundation
import XCTest
@testable import EditingCore

final class MotionTests: XCTestCase {
    private func fixture(_ kind: MediaAsset.Kind = .video) -> Project {
        let asset = MediaAsset(filename: "test", kind: kind, durationTicks: 3600)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 120, sourceDurationTicks: 1800, timelineStartTicks: 40)
        return Project(assets: [asset], clips: [clip])
    }

    func testCurvesStayWithinOverscanAndInterpolateAtFractionalCuts() throws {
        var project = fixture(.image)
        for preset in MotionPreset.allCases where preset != .custom {
            try project.setMotion(clipID: project.clips[0].id, preset: preset)
            let path = try XCTUnwrap(MotionPath(clip: project.clips[0]))
            let cuts = path.interiorCuts
            XCTAssertEqual(cuts, Array(Set(cuts)).sorted())
            XCTAssertTrue(cuts.allSatisfy { $0 > 40 && $0 < 1840 })
            for tick in stride(from: 0.0, through: 1800, by: 3.75) {
                let pose = path.pose(elapsedTicks: tick)
                XCTAssertTrue((1...1.35).contains(pose.zoom))
                XCTAssertLessThanOrEqual(max(abs(pose.x), abs(pose.y)), (pose.zoom - 1) / 2)
            }
            let a = path.pose(elapsedTicks: 0)
            let b = path.pose(elapsedTicks: 21)
            let between = path.pose(elapsedTicks: 10.5)
            XCTAssertEqual(between.zoom, (a.zoom + b.zoom) / 2, accuracy: 1e-12)
            XCTAssertEqual(between.x, (a.x + b.x) / 2, accuracy: 1e-12)
            XCTAssertEqual(between.y, (a.y + b.y) / 2, accuracy: 1e-12)
            let end = path.pose(elapsedTicks: 1800)
            switch preset {
            case .pushIn: XCTAssertLessThan(a.zoom, end.zoom)
            case .pullOut: XCTAssertGreaterThan(a.zoom, end.zoom)
            case .driftLeft: XCTAssertGreaterThan(a.x, end.x)
            case .driftRight: XCTAssertLessThan(a.x, end.x)
            case .driftUp: XCTAssertGreaterThan(a.y, end.y)
            case .driftDown: XCTAssertLessThan(a.y, end.y)
            case .custom: XCTFail("Custom curve is tested separately")
            case .punch:
                XCTAssertEqual(a.zoom, 1)
                XCTAssertEqual(path.pose(elapsedTicks: 60).zoom, 1.35)
                XCTAssertEqual(path.pose(elapsedTicks: 480).zoom, 1)
                XCTAssertEqual(end.zoom, 1)
            }
        }
    }

    func testTrimSplitDuplicateKeepOriginalSourceCurve() throws {
        var project = fixture()
        let id = project.clips[0].id
        try project.setMotion(clipID: id, preset: .pushIn)
        let original = try XCTUnwrap(MotionPath(clip: project.clips[0]))
        let right = try project.split(clipID: id, atTimelineTick: 457)
        let left = try XCTUnwrap(MotionPath(clip: project.clips[0]))
        let tail = try XCTUnwrap(MotionPath(clip: project.clips[1]))
        XCTAssertEqual(left.pose(elapsedTicks: 417), tail.pose(elapsedTicks: 0))
        XCTAssertEqual(original.interiorCuts, left.interiorCuts + tail.interiorCuts)
        try project.trim(clipID: right, sourceStartTicks: 923, sourceDurationTicks: 370)
        try project.duplicate(clipID: right)
        for shot in project.clips.dropFirst() {
            let trimmed = try XCTUnwrap(MotionPath(clip: shot))
            XCTAssertEqual(trimmed.pose(elapsedTicks: 0), original.pose(elapsedTicks: 803))
            XCTAssertEqual(trimmed.pose(elapsedTicks: 370), original.pose(elapsedTicks: 1173))
        }
        try project.setMotion(clipID: right, preset: .pushIn)
        let reapplied = try XCTUnwrap(MotionPath(clip: project.clips[1]))
        XCTAssertEqual(reapplied.pose(elapsedTicks: 0).zoom, 1)
        XCTAssertEqual(reapplied.pose(elapsedTicks: 370).zoom, 1.22)
    }

    func testPersistenceHistoryAndLegacyVersions() throws {
        func check(_ project: Project, version: Int) throws {
            let bytes = try JSONEncoder().encode(project)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(object["version"] as? Int, version)
            XCTAssertEqual(try JSONDecoder().decode(Project.self, from: bytes), project)
        }
        var project = fixture()
        let id = project.clips[0].id
        try check(project, version: 1)
        var history = try ProjectHistory(project)
        try history.edit { try $0.setMotion(clipID: id, preset: .driftRight) }
        try check(history.current, version: 4)
        history.undo()
        XCTAssertEqual(project, history.current)
        history.redo()
        project = history.current
        let next = try project.duplicate(clipID: id)
        try project.setDip(into: next, durationTicks: 240)
        try check(project, version: 4)
        try project.setMotion(clipID: next, preset: nil)
        try project.setMotion(clipID: id, preset: nil)
        try check(project, version: 2)
    }

    func testExtendedPhotoMotionGradeKeyAndReopenedVersions() throws {
        let photo = MediaAsset(filename: "photo.png", kind: .image, durationTicks: 1800)
        let grade = try XCTUnwrap(ClipColorGrade(exposureQuarterStops: 4, contrastPercent: 110,
                                               saturationPercent: 90, warmthPercent: 5))
        let clip = Clip(assetID: photo.id, sourceDurationTicks: 1800,
                        colorGrade: grade, chromaKey: .standard)
        var project = Project(assets: [photo], clips: [clip])
        let oldBytes = try JSONEncoder().encode(project)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: oldBytes), project)
        try project.setMotion(clipID: clip.id, preset: .pushIn)
        try project.setPhotoDuration(clipID: clip.id, durationTicks: 4200)
        let bytes = try JSONEncoder().encode(project)
        let reopened = try JSONDecoder().decode(Project.self, from: bytes)
        XCTAssertEqual(reopened, project)
        XCTAssertEqual(reopened.clips.first?.colorGrade, grade)
        XCTAssertEqual(reopened.clips.first?.chromaKey, .standard)
        XCTAssertEqual(reopened.clips.first?.motion?.sourceEndTicks, 4200)
        XCTAssertEqual(try XCTUnwrap(MotionPath(clip: reopened.clips[0])).pose(elapsedTicks: 4200).zoom, 1.22)
        try project.setMotion(clipID: clip.id, preset: nil)
        let v3 = try JSONEncoder().encode(project)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: v3) as? [String: Any])?["version"] as? Int, 3)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: v3), project)
    }

    func testRejectUnsupportedSourcesAndCorruptedAnchors() throws {
        var reversed = fixture()
        try reversed.reverse(clipID: reversed.clips[0].id)
        var multi = fixture()
        multi.clips[0].visualLayout = ClipVisualLayout(webcam: .full)
        for before in [fixture(.audio), multi, reversed] {
            var project = before
            XCTAssertThrowsError(try project.setMotion(clipID: before.clips[0].id, preset: .punch))
            XCTAssertEqual(project, before)
        }
        var p = fixture()
        let id = p.clips[0].id
        try p.setMotion(clipID: id, preset: .pushIn)
        XCTAssertThrowsError(try p.reverse(clipID: id))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
        for version in [1, 2, 3] {
            object["version"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        for (start, end) in [(Int64.min, Int64.max), (121, 1920), (120, 1919), (120, 3601)] {
            p.clips[0].motion = ClipMotion(preset: .punch, sourceStartTicks: start, sourceEndTicks: end)
            XCTAssertThrowsError(try p.validate())
        }
    }

    func testTinyIntervalsAndLargeClocks() throws {
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: .max)
        let lengths: [Int64] = [1, 2, 7, 8, 11, .max]
        for length in lengths {
            let clip = Clip(assetID: asset.id, sourceStartTicks: .max - length, sourceDurationTicks: length,
                            timelineStartTicks: .max - length)
            var project = Project(assets: [asset], clips: [clip])
            try project.setMotion(clipID: clip.id, preset: .pushIn)
            let path = try XCTUnwrap(MotionPath(clip: project.clips[0]))
            XCTAssertEqual(path.interiorCuts.count, min(7, Int(length - 1)))
            XCTAssertEqual(path.pose(elapsedTicks: Double(length)).zoom, 1.22)
        }
    }
}
