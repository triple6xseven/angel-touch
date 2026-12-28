import Foundation
import XCTest
@testable import EditingCore

final class CleanPlateTests: XCTestCase {
    func testCleanPlateVersionSixPreservesPrivacyMotionAndReferenceAcrossEdits() throws {
        let r = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.3, height: 0.3))
        let plate = try XCTUnwrap(CleanPlate(region: r, referenceSourceTick: 1300))
        let mask = try XCTUnwrap(PrivacyMask(style: .cover, region: r))
        let video = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 1800)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 1200, privacyMask: mask)
        var p = Project(assets: [video], clips: [clip])
        try p.setMotion(clipID: clip.id, preset: .pushIn)
        try p.setCleanPlate(clipID: clip.id, plate: plate)
        let end = try p.split(clipID: clip.id, atTimelineTick: 600)
        _ = try p.duplicate(clipID: end)
        XCTAssertTrue(p.clips.allSatisfy { $0.cleanPlate == plate && $0.privacyMask == mask })
        XCTAssertThrowsError(try p.reverse(clipID: clip.id))
        let bytes = try JSONEncoder().encode(p)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: bytes), p)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 6)
        for version in 1...5 {
            object["version"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        let backup = try PortableDraftManifest(title: "Repair", project: p, originals: [.init(id: video.id, byteCount: 123)])
        let restored = try PortableDraftManifest.decode(backup.encoded()).remappingAssets([video.id: UUID()])
        XCTAssertEqual(restored.clips.map(\.cleanPlate), p.clips.map(\.cleanPlate))
        XCTAssertEqual(restored.clips.map(\.privacyMask), p.clips.map(\.privacyMask))
    }

    func testInvalidReferenceAndTooLargePatchAreRejectedWithoutEditing() throws {
        XCTAssertNil(CleanPlate(region: .full, referenceSourceTick: 0))
        let r = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.3, height: 0.3))
        XCTAssertNil(CleanPlate(region: r, referenceSourceTick: -1))
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 1200)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1200)
        var p = Project(assets: [asset], clips: [clip])
        let old = p
        let invalid = try XCTUnwrap(CleanPlate(region: r, referenceSourceTick: 1200))
        XCTAssertThrowsError(try p.setCleanPlate(clipID: clip.id, plate: invalid))
        XCTAssertEqual(p, old)
    }
}
