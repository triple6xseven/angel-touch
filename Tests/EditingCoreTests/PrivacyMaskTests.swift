import Foundation
import XCTest
@testable import EditingCore

final class PrivacyMaskTests: XCTestCase {
    func testUnionAndVersionedSourceAnchoredEdits() throws {
        let a = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.2, width: 0.2, height: 0.3))
        let b = try XCTUnwrap(UnitRegion(x: 0.5, y: 0.4, width: 0.2, height: 0.2))
        let mask = try XCTUnwrap(PrivacyMask(style: .cover, region: a,
            samples: [.init(tick: 100, region: a), .init(tick: 200, region: b), .init(tick: 300, region: b)]))
        let union = try XCTUnwrap(mask.region(at: 150))
        XCTAssertEqual(union.x, a.x)
        XCTAssertEqual(union.x + union.width, b.x + b.width, accuracy: 1e-12)
        XCTAssertEqual(union.y + union.height, b.y + b.height, accuracy: 1e-12)
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 600)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 100, sourceDurationTicks: 200)
        var p = Project(assets: [asset], clips: [clip])
        try p.setPrivacyMask(clipID: clip.id, mask: mask)
        let original = p
        try p.setMotion(clipID: clip.id, preset: .pushIn)
        let data = try JSONEncoder().encode(p)
        let reopened = try JSONDecoder().decode(Project.self, from: data)
        XCTAssertEqual(reopened, p)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 5)
        for version in 1...4 {
            object["version"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        let tail = try p.split(clipID: clip.id, atTimelineTick: 100)
        _ = try p.duplicate(clipID: tail)
        XCTAssertTrue(p.clips.allSatisfy { $0.privacyMask == mask })
        XCTAssertThrowsError(try p.reverse(clipID: clip.id))
        var expanded = original
        XCTAssertThrowsError(try expanded.rippleTrim(clipID: clip.id, sourceStartTicks: 0, sourceDurationTicks: 300))
        XCTAssertEqual(expanded, original)
    }

    func testRejectMissingTrackingAndAudioAndKeepFixedPhotos() throws {
        let r = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        XCTAssertNil(PrivacyMask(style: .blur, region: r, samples: [.init(tick: 1, region: r), .init(tick: 122, region: r)]))
        XCTAssertNil(PrivacyMask(style: .blur, region: r, samples: [.init(tick: 5, region: r), .init(tick: 5, region: r)]))
        let fixed = try XCTUnwrap(PrivacyMask(style: .pixelate, region: r))
        let photo = MediaAsset(filename: "photo.png", kind: .image, durationTicks: 1800)
        let clip = Clip(assetID: photo.id, sourceDurationTicks: 1800, privacyMask: fixed)
        var p = Project(assets: [photo], clips: [clip])
        try p.setPhotoDuration(clipID: clip.id, durationTicks: 4200)
        XCTAssertEqual(p.clips[0].privacyMask, fixed)
        let audio = MediaAsset(filename: "song.wav", kind: .audio, durationTicks: 1800)
        let a = Clip(assetID: audio.id, sourceDurationTicks: 1800)
        var invalid = Project(assets: [audio], clips: [a])
        XCTAssertThrowsError(try invalid.setPrivacyMask(clipID: a.id, mask: fixed))
        XCTAssertNil(invalid.clips[0].privacyMask)
    }
}
