import XCTest
@testable import EditingCore

final class TimedPictureEffectTests: XCTestCase {
    private func fixture() -> (Project, Clip) {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 10_000)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 600, sourceDurationTicks: 1200, timelineStartTicks: 200)
        return (Project(assets: [asset], clips: [clip]), clip)
    }
    private func schema(_ p: Project) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        return object["version"] as! Int
    }
    func testEnvelopeBoundariesAndHalfOpenRange() throws {
        let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 80, envelope: .breathe, sourceStart: 600, sourceDuration: 1200))
        let clock = try XCTUnwrap(ClipTimeMap(sourceStart: 600, sourceDuration: 1200, timelineStart: 200, timelineDuration: 1200))
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 0), 0)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 120), 0.4, accuracy: 1e-12)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 240), 0.8, accuracy: 1e-12)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 960), 0.8, accuracy: 1e-12)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 1080), 0.4, accuracy: 1e-12)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: 1200), 0)
        XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: .nan), 0)
    }
    func testSplitRetimingPreservesSourceAnchor() throws {
        let (p0, clip) = fixture()
        var p = p0
        let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 100, envelope: .breathe, sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        let steady = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        let plan = try XCTUnwrap(VelocityPlan(pieces: [steady, fast]))
        p.clips[0].velocityPlan = plan
        try p.validate()
        let original = try XCTUnwrap(p.clips[0].timeMap)
        XCTAssertEqual(fx.amount(clock: original, elapsedTimelineTicks: 240), 0.5, accuracy: 1e-12)
        let right = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let next = try XCTUnwrap(p.clips.first(where: { $0.id == right }))
        XCTAssertEqual(next.pictureEffect, fx)
        let map = try XCTUnwrap(next.timeMap)
        XCTAssertEqual(fx.amount(clock: map, elapsedTimelineTicks: 240),
                       fx.amount(clock: original, elapsedTimelineTicks: 1440), accuracy: 1e-12)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(try schema(p), Project.pictureEffectFormatVersion)
    }
    func testRGBSplitOffsetBoundedAndSameSourceEnvelope() throws {
        XCTAssertEqual(try XCTUnwrap(TimedPictureEffect.rgbOffset(shortEdge: 192, amount: 1)), 7.68, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(TimedPictureEffect.rgbOffset(shortEdge: 4096, amount: 1)), 24, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(TimedPictureEffect.rgbOffset(shortEdge: 1080, amount: 0.5)), 12, accuracy: 1e-12)
        XCTAssertEqual(TimedPictureEffect.rgbOffset(shortEdge: 320, amount: 0), 0)
        XCTAssertNil(TimedPictureEffect.rgbOffset(shortEdge: 0, amount: 1))
        XCTAssertNil(TimedPictureEffect.rgbOffset(shortEdge: .infinity, amount: 1))
        XCTAssertNil(TimedPictureEffect.rgbOffset(shortEdge: 320, amount: .nan))
        XCTAssertNil(TimedPictureEffect.rgbOffset(shortEdge: 320, amount: 1.01))
        let (p0, clip) = fixture()
        var p = p0
        let split = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 70, envelope: .breathe,
                                                    sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffect(clipID: clip.id, effect: split)
        XCTAssertEqual(try schema(p), Project.pictureEffectFormatVersion)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        let clock = try XCTUnwrap(clip.timeMap)
        XCTAssertEqual(split.amount(clock: clock, elapsedTimelineTicks: 120), 0.35, accuracy: 1e-12)
    }
    func testShakePoseDeterministicAndCoversEveryCrop() throws {
        for step in 0..<12_000 {
            let time = Double(step) / 30
            for strength in [0.0, 0.1, 0.55, 1.0] {
                let pose = try XCTUnwrap(TimedPictureEffect.shakePose(seconds: time, amount: strength))
                XCTAssertTrue(pose.coversCrop)
                XCTAssertLessThanOrEqual(abs(pose.x), 0.03 * strength + 1e-12)
                XCTAssertLessThanOrEqual(abs(pose.y), 0.024 * strength + 1e-12)
                XCTAssertEqual(pose.zoom, 1 + 0.066 * strength, accuracy: 1e-12)
                XCTAssertEqual(pose, TimedPictureEffect.shakePose(seconds: time, amount: strength))
            }
        }
        XCTAssertNil(TimedPictureEffect.shakePose(seconds: .nan, amount: 1))
        XCTAssertNil(TimedPictureEffect.shakePose(seconds: 1, amount: 1.1))
        let zero = try XCTUnwrap(TimedPictureEffect.shakePose(seconds: 1, amount: 0))
        XCTAssertEqual(zero.x, 0); XCTAssertEqual(zero.y, 0); XCTAssertEqual(zero.zoom, 1)
    }
    func testShakeSourceClockMatchesAfterSplitAndVariableSpeed() throws {
        let (p0, clip) = fixture()
        var p = p0
        let shake = try XCTUnwrap(TimedPictureEffect(style: .cameraShake, intensityPercent: 70, envelope: .steady,
                                                    sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffect(clipID: clip.id, effect: shake)
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        let plan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        p.clips[0].velocityPlan = plan
        try p.validate()
        let map = try XCTUnwrap(p.clips[0].timeMap)
        let anchor = try XCTUnwrap(shake.sample(clock: map, elapsedTimelineTicks: 1440))
        let id = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let right = try XCTUnwrap(p.clips.first { $0.id == id })
        let rightMap = try XCTUnwrap(right.timeMap)
        let after = try XCTUnwrap(shake.sample(clock: rightMap, elapsedTimelineTicks: 240))
        XCTAssertEqual(anchor, after)
        XCTAssertEqual(TimedPictureEffect.shakePose(seconds: anchor.sourceSeconds, amount: anchor.amount),
                       TimedPictureEffect.shakePose(seconds: after.sourceSeconds, amount: after.amount))
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(try schema(p), Project.pictureEffectFormatVersion)
    }
    func testShutterUsesOutputClockAndNeverCrossesCuts() throws {
        let fx = try XCTUnwrap(TimedPictureEffect(style: .cameraMotionBlur, intensityPercent: 100, envelope: .steady,
                                                sourceStart: 600, sourceDuration: 1200))
        let clock = try XCTUnwrap(ClipTimeMap(sourceStart: 600, sourceDuration: 1200, timelineStart: 100,
                                             timelineDuration: 2400))
        let mid = try XCTUnwrap(fx.shutter(clock: clock, elapsedTimelineTicks: 1200))
        XCTAssertEqual(mid.leftTimelineTicks, 1195)
        XCTAssertEqual(mid.rightTimelineTicks, 1205)
        XCTAssertEqual(mid.left, TimedPictureEffect.shakePose(seconds: 597.5/600, amount: 1))
        XCTAssertEqual(mid.right, TimedPictureEffect.shakePose(seconds: 602.5/600, amount: 1))
        XCTAssertFalse(mid.isStatic)
        XCTAssertTrue(mid.left.coversCrop && mid.center.coversCrop && mid.right.coversCrop)
        let start = try XCTUnwrap(fx.shutter(clock: clock, elapsedTimelineTicks: 0))
        XCTAssertEqual(start.leftTimelineTicks, 0)
        XCTAssertEqual(start.left, start.center)
        let end = try XCTUnwrap(fx.shutter(clock: clock, elapsedTimelineTicks: 2399))
        XCTAssertLessThan(end.rightTimelineTicks, 2400)
        XCTAssertNil(fx.shutter(clock: clock, elapsedTimelineTicks: 2400))
        XCTAssertNil(fx.shutter(clock: clock, elapsedTimelineTicks: -0.01))
        let breathe = try XCTUnwrap(TimedPictureEffect(style: .cameraMotionBlur, intensityPercent: 100, envelope: .breathe,
                                                       sourceStart: 600, sourceDuration: 1200))
        XCTAssertNil(breathe.shutter(clock: clock, elapsedTimelineTicks: 0))
    }
    func testShutterClampsAtSplitAndRetainsCanonicalSourcePhase() throws {
        let (p0, clip) = fixture()
        var p = p0
        let fx = try XCTUnwrap(TimedPictureEffect(style: .cameraMotionBlur, intensityPercent: 80, envelope: .steady,
                                                 sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        p.clips[0].velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        let original = try XCTUnwrap(p.clips[0].timeMap)
        let old = try XCTUnwrap(fx.shutter(clock: original, elapsedTimelineTicks: 1440))
        let id = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let right = try XCTUnwrap(p.clips.first { $0.id == id })
        let map = try XCTUnwrap(right.timeMap)
        let new = try XCTUnwrap(fx.shutter(clock: map, elapsedTimelineTicks: 240))
        XCTAssertEqual(old.left, new.left); XCTAssertEqual(old.center, new.center); XCTAssertEqual(old.right, new.right)
        let atCut = try XCTUnwrap(fx.shutter(clock: map, elapsedTimelineTicks: 0))
        XCTAssertEqual(atCut.leftTimelineTicks, 0)
        XCTAssertEqual(atCut.left, atCut.center)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testVersionGateRemovalAndMalformedAnchor() throws {
        let (p0, clip) = fixture()
        var p = p0
        let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 55, envelope: .steady, sourceStart: 600, sourceDuration: 1200))
        XCTAssertEqual(try schema(p), 1)
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        XCTAssertEqual(try schema(p), 9)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String:Any]
        object["version"] = 8
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        try p.setPictureEffect(clipID: clip.id, effect: nil)
        XCTAssertEqual(p, p0)
        XCTAssertEqual(try schema(p), 1)
        XCTAssertNil(TimedPictureEffect(intensityPercent: 0, envelope: .steady, sourceStart: 0, sourceDuration: 1))
        XCTAssertNil(TimedPictureEffect(intensityPercent: 101, envelope: .steady, sourceStart: 0, sourceDuration: 1))
        XCTAssertNil(TimedPictureEffect(intensityPercent: 100, envelope: .steady, sourceStart: Int64.max, sourceDuration: 1))
        let outside = try XCTUnwrap(TimedPictureEffect(intensityPercent: 55, envelope: .steady, sourceStart: 9_999, sourceDuration: 2))
        XCTAssertThrowsError(try p.setPictureEffect(clipID: clip.id, effect: outside))
        XCTAssertEqual(p,p0)
    }
}
