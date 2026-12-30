import Foundation
import XCTest
@testable import EditingCore

final class TimelineAudioPitchTests: XCTestCase {
    private func fields(_ project: Project) throws -> [String:Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as? [String:Any])
    }

    func testModeHasExplicitVersionAndDoesNotMutateSourceOrClock() throws {
        let asset = MediaAsset(filename: "audio.wav", kind: .audio, durationTicks: 1200)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1200, playbackSpeed: .half)
        let original = Project(assets: [asset], clips: [clip])
        XCTAssertTrue(original.hasRetimedClips)
        XCTAssertEqual(try fields(original)["version"] as? Int, 7)
        XCTAssertNil(try fields(original)["audioPitch"])
        var history = try ProjectHistory(original)
        try history.edit { $0.audioPitch = .followSpeed }
        let changed = history.current
        XCTAssertEqual(changed.clips, original.clips)
        XCTAssertEqual(changed.assets, original.assets)
        XCTAssertEqual(try fields(changed)["version"] as? Int, 12)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(changed)), changed)
        let snapshot = try BackgroundExportSnapshot(projectKey: "pitch", project: changed)
        history.undo()
        XCTAssertEqual(history.current, original)
        XCTAssertEqual(snapshot.project.audioPitch, .followSpeed)
        history.redo()
        XCTAssertEqual(history.current, changed)
        try history.edit { $0.audioPitch = .preserve }
        XCTAssertEqual(history.current, original)
        XCTAssertEqual(try fields(history.current)["version"] as? Int, 7)
    }

    func testInvalidEnvelopeIsRejectedAndLegacyDefaultsToPreserve() throws {
        let p = Project()
        let old = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: old).audioPitch, .preserve)
        var object = try fields(p)
        object["audioPitch"] = "followSpeed"
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        object["version"] = 12
        object["audioPitch"] = "preserve"
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        object["audioPitch"] = "unknown"
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        object.removeValue(forKey: "audioPitch")
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    func testUnityAndMixedRateDetectionAndCreativeTransitionRoundTrip() throws {
        let asset = MediaAsset(filename: "v.mov", kind: .video, durationTicks: 1200)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 600)
        var p = Project(assets: [asset], clips: [clip, Clip(assetID: asset.id, sourceDurationTicks: 600,timelineStartTicks:600)])
        try p.setVelocityPlan(clipID: clip.id, plan: XCTUnwrap(VelocityPlan.constant(sourceTicks:600,speed:nil)))
        XCTAssertNil(p.clips[0].velocityPlan)
        XCTAssertFalse(p.hasRetimedClips)
        try p.setTransition(into: p.clips[1].id, durationTicks: 120, style: .white)
        XCTAssertEqual(try fields(p)["version"] as? Int, 11)
        p.audioPitch = .followSpeed
        XCTAssertEqual(try fields(p)["version"] as? Int, 12)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertFalse(p.hasRetimedClips)
        let a = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 600))
        let b = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 150))
        try p.setVelocityPlan(clipID: clip.id, plan: XCTUnwrap(VelocityPlan(pieces:[a,b])))
        try p.validate()
        XCTAssertTrue(p.hasRetimedClips)
    }
}
