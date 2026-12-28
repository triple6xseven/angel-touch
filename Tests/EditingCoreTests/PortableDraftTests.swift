import Foundation
import XCTest
@testable import EditingCore

final class PortableDraftTests: XCTestCase {
    private func fixture() throws -> PortableDraftManifest {
        let photo = MediaAsset(filename: "photo.png", kind: .image, durationTicks: 4200)
        let clip = Clip(assetID: photo.id, sourceDurationTicks: 4200, colorGrade: .neutral, chromaKey: .standard)
        var project = Project(assets: [photo], clips: [clip])
        try project.setMotion(clipID: clip.id, preset: .pushIn)
        return try PortableDraftManifest(title: "Clip / one", project: project,
                                         originals: [.init(id: photo.id, byteCount: 123)])
    }

    func testExactEnvelopeAndSourceIDRemapRetainEffectsClock() throws {
        let original = try fixture()
        let data = try original.encoded()
        XCTAssertEqual(try PortableDraftManifest.decode(data), original)
        XCTAssertEqual(try original.archiveByteCount(manifestBytes: data.count), UInt64(8 + 4 + data.count + 32 + 123 + 32))
        let old = original.project.assets[0].id, fresh = UUID()
        let copy = try original.remappingAssets([old: fresh])
        XCTAssertEqual(copy.assets[0].id, fresh)
        XCTAssertEqual(copy.assets[0].durationTicks, 4200)
        var expected = original.project.clips[0]
        expected.assetID = fresh
        XCTAssertEqual(copy.clips, [expected])
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(copy)), copy)
        XCTAssertThrowsError(try original.remappingAssets([old: old]))
        XCTAssertThrowsError(try original.remappingAssets([:]))
    }

    func testUnknownVersionWrongIDsAndPayloadSizeRejected() throws {
        let original = try fixture()
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: original.encoded()) as? [String: Any])
        object["version"] = 2
        XCTAssertThrowsError(try PortableDraftManifest.decode(JSONSerialization.data(withJSONObject: object)))
        object["version"] = 1
        object["originals"] = [["id": UUID().uuidString, "byteCount": 123]]
        XCTAssertThrowsError(try PortableDraftManifest.decode(JSONSerialization.data(withJSONObject: object)))
        XCTAssertThrowsError(try PortableDraftManifest(title: "x", project: original.project,
            originals: [.init(id: original.project.assets[0].id, byteCount: .max)]))
        XCTAssertThrowsError(try PortableDraftManifest(title: "x", project: original.project, originals: []))
        XCTAssertThrowsError(try PortableDraftManifest.decode(Data(repeating: 0, count: PortableDraftManifest.maximumManifestBytes + 1)))
    }
}
