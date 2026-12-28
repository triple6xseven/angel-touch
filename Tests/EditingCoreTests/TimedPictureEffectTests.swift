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

    func testCustomCurveExactPointsAndBoundedSmoothInterpolation() throws {
        let points = [0, 100, 0, 50, 0]
        let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 80, envelope: .custom,
            sourceStart: 600, sourceDuration: 1200, controlPoints: points))
        let clock = try XCTUnwrap(ClipTimeMap(sourceStart: 600, sourceDuration: 1200,
                                               timelineStart: 100, timelineDuration: 1200))
        for (tick, expected) in [(0.0, 0.0), (150, 0.4), (300, 0.8), (450, 0.4),
                                 (600, 0), (750, 0.2), (900, 0.4), (1050, 0.2), (1200, 0)] {
            XCTAssertEqual(fx.amount(clock: clock, elapsedTimelineTicks: tick), expected, accuracy: 1e-12)
        }
        for step in 0...4000 {
            let progress = Double(step) / 4000
            let amount = TimedPictureEffect.multiplier(envelope: .custom, progress: progress, controlPoints: points)
            XCTAssertTrue((0...1).contains(amount))
            XCTAssertEqual(amount * 0.8, fx.amount(clock: clock, elapsedTimelineTicks: progress * 1200), accuracy: 1e-12)
        }
        XCTAssertEqual(TimedPictureEffect.multiplier(envelope: .custom, progress: .nan, controlPoints: points), 0)
    }

    func testCustomCurveSurvivesSplitAndVelocityWithoutRestart() throws {
        let (p0, clip) = fixture()
        var p = p0
        let fx = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 90, envelope: .custom,
            sourceStart: 600, sourceDuration: 1200, controlPoints: [0, 100, 20, 75, 0]))
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        p.clips[0].velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        let before = try XCTUnwrap(p.clips[0].timeMap)
        let id = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let right = try XCTUnwrap(p.clips.first { $0.id == id })
        let after = try XCTUnwrap(right.timeMap)
        XCTAssertEqual(right.pictureEffect, fx)
        for t in 0..<300 {
            XCTAssertEqual(fx.amount(clock: before, elapsedTimelineTicks: 1200 + Double(t)),
                           fx.amount(clock: after, elapsedTimelineTicks: Double(t)), accuracy: 1e-12)
        }
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testCustomCurveMalformedDataRejectedAndLegacyEncodingStable() throws {
        for points in [nil, [], [0, 50], [0, 0, 0, 0, 101], [-1, 0, 0, 0, 0], Array(repeating: 1, count: 6)] as [[Int]?] {
            XCTAssertNil(TimedPictureEffect(intensityPercent: 80, envelope: .custom,
                sourceStart: 0, sourceDuration: 1200, controlPoints: points))
        }
        XCTAssertNil(TimedPictureEffect(intensityPercent: 80, envelope: .steady,
            sourceStart: 0, sourceDuration: 1200, controlPoints: [0, 100, 0, 100, 0]))
        let legacy = Data(#"{"style":"cinematicGlow","intensityPercent":80,"envelope":"breathe","sourceStart":0,"sourceDuration":1200}"#.utf8)
        let old = try JSONDecoder().decode(TimedPictureEffect.self, from: legacy)
        XCTAssertNil(old.controlPoints)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        XCTAssertNil(encoded["controlPoints"])
        var bad = encoded
        bad["envelope"] = "custom"
        XCTAssertThrowsError(try JSONDecoder().decode(TimedPictureEffect.self, from: JSONSerialization.data(withJSONObject: bad)))
        bad["controlPoints"] = [0, 100, 999, 100, 0]
        XCTAssertThrowsError(try JSONDecoder().decode(TimedPictureEffect.self, from: JSONSerialization.data(withJSONObject: bad)))
    }

    func testFilmGrainTileBoundAndNeutralDistribution() throws {
        let data = TimedPictureEffect.grainTileRGBA()
        XCTAssertEqual(data, TimedPictureEffect.grainTileRGBA())
        let side = TimedPictureEffect.grainTileSide
        XCTAssertEqual(data.count, side * side * 4)
        var sum = 0, squareSum = 0
        data.withUnsafeBytes { raw in
            let v = raw.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: v.count, by: 4) {
                let x = Int(v[i])
                XCTAssertTrue((52...203).contains(x))
                XCTAssertEqual(v[i], v[i+1]); XCTAssertEqual(v[i], v[i+2]); XCTAssertEqual(v[i+3], 255)
                sum += x; squareSum += x*x
            }
        }
        let mean = Double(sum) / Double(side*side)
        let sigma = sqrt(Double(squareSum) / Double(side*side) - mean*mean)
        XCTAssertEqual(mean, 127.5, accuracy: 1)
        XCTAssertGreaterThan(sigma, 43)
        XCTAssertLessThan(sigma, 45)
    }

    func testFilmGrainPhaseIsBoundedAndSourceAnchored() throws {
        let phase = try XCTUnwrap(TimedPictureEffect.grainPhase(seconds: 0, shortEdge: 192))
        XCTAssertEqual(phase.x, 0); XCTAssertEqual(phase.y, 0); XCTAssertEqual(phase.scale, 1)
        let next = try XCTUnwrap(TimedPictureEffect.grainPhase(seconds: 1.1/24, shortEdge: 2160))
        XCTAssertEqual(next.x, 73); XCTAssertEqual(next.y, 151); XCTAssertEqual(next.scale, 3)
        XCTAssertNil(TimedPictureEffect.grainPhase(seconds: .nan, shortEdge: 192))
        XCTAssertNil(TimedPictureEffect.grainPhase(seconds: 1, shortEdge: .infinity))
        let huge = try XCTUnwrap(TimedPictureEffect.grainPhase(seconds: .greatestFiniteMagnitude, shortEdge: 720))
        XCTAssertTrue((0..<256).contains(huge.x) && (0..<256).contains(huge.y))
        let (p0, clip) = fixture()
        var p = p0
        let fx = try XCTUnwrap(TimedPictureEffect(style: .filmGrain, intensityPercent: 70, envelope: .steady,
            sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        let map = try XCTUnwrap(clip.timeMap)
        let id = try p.split(clipID: clip.id, atTimelineTick: 800)
        let after = try XCTUnwrap(p.clips.first { $0.id == id }?.timeMap)
        let a = try XCTUnwrap(fx.sample(clock: map, elapsedTimelineTicks: 900))
        let b = try XCTUnwrap(fx.sample(clock: after, elapsedTimelineTicks: 300))
        XCTAssertEqual(a, b)
        XCTAssertEqual(TimedPictureEffect.grainPhase(seconds: a.sourceSeconds, shortEdge: 720),
                       TimedPictureEffect.grainPhase(seconds: b.sourceSeconds, shortEdge: 720))
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    func testStackVersionCanonicalizationAndAtomicLimits() throws {
        let (p0, clip) = fixture()
        var p = p0
        func effect(_ style: TimedPictureEffect.Style, _ start: Int64 = 600) throws -> TimedPictureEffect {
            try XCTUnwrap(TimedPictureEffect(style: style, intensityPercent: 70, envelope: .steady,
                sourceStart: start, sourceDuration: 1200))
        }
        let glow = try effect(.cinematicGlow), rgb = try effect(.rgbSplit), grain = try effect(.filmGrain)
        let shake = try effect(.cameraShake), blur = try effect(.cameraMotionBlur)
        try p.setPictureEffects(clipID: clip.id, effects: [rgb, glow, grain])
        XCTAssertEqual(p.clips[0].pictureEffects, [rgb, glow, grain])
        XCTAssertNil(p.clips[0].pictureEffect)
        XCTAssertEqual(try schema(p), 10)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        let saved = p
        for invalid in [[glow, glow], [shake, blur], [rgb, glow, grain, shake], [glow, try effect(.rgbSplit, 9500)]] {
            XCTAssertThrowsError(try p.setPictureEffects(clipID: clip.id, effects: invalid))
            XCTAssertEqual(p, saved)
        }
        XCTAssertThrowsError(try p.reverse(clipID: clip.id)); XCTAssertEqual(p, saved)
        try p.setPictureEffects(clipID: clip.id, effects: [glow, rgb])
        XCTAssertEqual(p.clips[0].pictureEffects, [glow, rgb])
        XCTAssertEqual(try schema(p), 10)
        try p.setPictureEffects(clipID: clip.id, effects: [glow])
        XCTAssertEqual(p.clips[0].pictureEffect, glow)
        XCTAssertNil(p.clips[0].pictureEffectStack)
        XCTAssertEqual(try schema(p), 9)
        try p.setPictureEffects(clipID: clip.id, effects: [])
        XCTAssertEqual(p, p0)
        XCTAssertEqual(try schema(p), 1)
        XCTAssertFalse(TimedPictureEffect.availableStyles(in: [shake]).contains(.cameraMotionBlur))
    }

    func testStackRejectsDualRepresentationAndDowngradedFormat() throws {
        let (p0, clip) = fixture()
        var p = p0
        let first = try XCTUnwrap(TimedPictureEffect(intensityPercent: 100, envelope: .steady, sourceStart: 600, sourceDuration: 1200))
        let second = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 60, envelope: .breathe, sourceStart: 600, sourceDuration: 1200))
        try p.setPictureEffects(clipID: clip.id, effects: [first, second])
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String:Any]
        object["version"] = 9
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        object["version"] = 10
        var clips = object["clips"] as! [[String:Any]]
        let list = clips[0]["pictureEffectStack"] as! [[String:Any]]
        clips[0]["pictureEffect"] = list[0]
        object["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        clips[0].removeValue(forKey: "pictureEffect")
        clips[0]["pictureEffectStack"] = [list[0]]
        object["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        clips[0]["pictureEffectStack"] = []
        object["clips"] = clips
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    func testStackKeepsIndependentAnchorsAndOrderOnSplitAndRetiming() throws {
        let (p0, clip) = fixture()
        var p = p0
        let a = try XCTUnwrap(TimedPictureEffect(intensityPercent: 100, envelope: .custom,
            sourceStart: 600, sourceDuration: 1200, controlPoints: [0,100,0,50,0]))
        let b = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 65, envelope: .breathe,
            sourceStart: 800, sourceDuration: 800))
        try p.setPictureEffects(clipID: clip.id, effects: [a,b])
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        p.clips[0].velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        let before = try XCTUnwrap(p.clips[0].timeMap)
        let id = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let right = try XCTUnwrap(p.clips.first { $0.id == id })
        let after = try XCTUnwrap(right.timeMap)
        XCTAssertEqual(right.pictureEffects, [a,b])
        for t in 0..<300 {
            for fx in right.pictureEffects {
                XCTAssertEqual(fx.amount(clock: before, elapsedTimelineTicks: 1200 + Double(t)),
                               fx.amount(clock: after, elapsedTimelineTicks: Double(t)), accuracy: 1e-12)
            }
        }
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(try schema(p), 10)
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
