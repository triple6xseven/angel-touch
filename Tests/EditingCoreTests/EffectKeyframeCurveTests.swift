import XCTest
@testable import EditingCore

final class EffectKeyframeCurveTests: XCTestCase {
    typealias K = EffectKeyframeCurve.Keyframe

    private func fixture() throws -> EffectKeyframeCurve {
        try XCTUnwrap(EffectKeyframeCurve(points: [
            K(position: 0, value: 0), K(position: 170, value: 100),
            K(position: 315, value: 0), K(position: 790, value: 65), K(position: 1000, value: 0)
        ]))
    }

    func testNonuniformTimeAndBounds() throws {
        let c = try fixture()
        for k in c.points {
            XCTAssertEqual(c.multiplier(progress: Double(k.position)/1000), Double(k.value)/100, accuracy: 1e-12)
        }
        XCTAssertEqual(c.multiplier(progress: 0.085), 0.5, accuracy: 1e-12)
        XCTAssertEqual(c.multiplier(progress: 0.2425), 0.5, accuracy: 1e-12)
        for t in 0...10_000 {
            let p = Double(t)/10_000
            let v = c.multiplier(progress: p)
            XCTAssertTrue((0...1).contains(v))
        }
        XCTAssertEqual(c.multiplier(progress: .infinity), 0)
        XCTAssertEqual(c.multiplier(progress: -0.01), 0)
        let narrow = try XCTUnwrap(EffectKeyframeCurve(points: [
            K(position: 0, value: 0), K(position: 1, value: 100), K(position: 2, value: 0), K(position: 1000, value: 0)
        ]))
        XCTAssertEqual(narrow.multiplier(progress: 0.001), 1)
        XCTAssertEqual(narrow.multiplier(progress: 0.002), 0)
    }

    func testFixedConversionPreservesEverySample() throws {
        let fixed = [0, 100, 20, 75, 0]
        let c = try XCTUnwrap(EffectKeyframeCurve.fixed(fixed))
        for t in 0...4000 {
            let p = Double(t)/4000
            XCTAssertEqual(c.multiplier(progress: p),
                TimedPictureEffect.multiplier(envelope: .custom, progress: p, controlPoints: fixed),
                accuracy: 1e-12)
        }
    }

    func testOpeningKeysPreservesExistingSteadyAndBreathe() throws {
        for envelope in [TimedPictureEffect.Envelope.steady, .breathe] {
            let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 70, envelope: envelope,
                                                       sourceStart: 0, sourceDuration: 1200))
            let curve = try XCTUnwrap(fx.editableKeyframes)
            for i in 0...2000 {
                let t = Double(i)/2000
                XCTAssertEqual(curve.multiplier(progress: t),
                               TimedPictureEffect.multiplier(envelope: envelope, progress: t), accuracy: 1e-12)
            }
        }
    }

    func testEditingNeverCrossesNeighborsOrDeletesEndpoints() throws {
        let c = try fixture()
        XCTAssertNil(c.removing(at: 0)); XCTAssertNil(c.removing(at: 4))
        XCTAssertNil(c.replacing(at: 1, position: 315, value: 50))
        XCTAssertNil(c.replacing(at: 0, position: 1, value: 0))
        XCTAssertNil(c.replacing(at: 2, position: 315, value: 101))
        XCTAssertNil(c.inserting(position: 170))
        let inserted = try XCTUnwrap(c.inserting(position: 85))
        XCTAssertEqual(inserted.points[1], K(position: 85, value: 50))
        let moved = try XCTUnwrap(inserted.replacing(at: 1, position: 100, value: 33))
        XCTAssertEqual(moved.points[1], K(position: 100, value: 33))
        XCTAssertEqual(moved.removing(at: 1), c)
        let full = try XCTUnwrap(EffectKeyframeCurve(points: [K(position: 0, value: 0)] +
            (1...14).map { K(position: $0, value: 1) } + [K(position: 1000, value: 0)]))
        XCTAssertNil(full.inserting(position: 500))
        XCTAssertEqual(c.points.count, 5)
    }

    func testMalformedCurveAndConflictingPayloadRefused() throws {
        let c = try fixture()
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(EffectKeyframeCurve.self, from: encoder.encode(c)), c)
        for bad in [#"{"points":[{"position":0,"value":0},{"position":0,"value":100},{"position":1000,"value":0}]}"#,
                    #"{"points":[{"position":0,"value":0},{"position":1000,"value":-1}]}"#,
                    #"{"points":[{"position":1,"value":0},{"position":1000,"value":0}]}"#] {
            XCTAssertThrowsError(try decoder.decode(EffectKeyframeCurve.self, from: Data(bad.utf8)))
        }
        XCTAssertNil(TimedPictureEffect(intensityPercent: 80, envelope: .keyframes, sourceStart: 0, sourceDuration: 100))
        XCTAssertNil(TimedPictureEffect(intensityPercent: 80, envelope: .steady, sourceStart: 0, sourceDuration: 100, keyframeCurve: c))
        XCTAssertNil(TimedPictureEffect(intensityPercent: 80, envelope: .keyframes, sourceStart: 0, sourceDuration: 100,
                                         controlPoints: [0, 100, 0, 100, 0], keyframeCurve: c))
        let fx = try XCTUnwrap(TimedPictureEffect(intensityPercent: 80, envelope: .keyframes,
                                                   sourceStart: 0, sourceDuration: 100, keyframeCurve: c))
        XCTAssertEqual(try decoder.decode(TimedPictureEffect.self, from: encoder.encode(fx)), fx)
    }

    func testRealProjectClockAndIndependentHistory() throws {
        let c = try fixture()
        let media = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 10_000)
        let clip = Clip(assetID: media.id, sourceStartTicks: 600, sourceDurationTicks: 1200, timelineStartTicks: 200)
        var p = Project(assets: [media], clips: [clip])
        let fx = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 80, envelope: .keyframes,
                                                   sourceStart: 600, sourceDuration: 1200, keyframeCurve: c))
        try p.setPictureEffect(clipID: clip.id, effect: fx)
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        p.clips[0].velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        let before = try XCTUnwrap(p.clips[0].timeMap)
        XCTAssertEqual(fx.amount(clock: before, elapsedTimelineTicks: 408), 0.8, accuracy: 1e-12)
        let rightID = try p.split(clipID: clip.id, atTimelineTick: 1400)
        let right = try XCTUnwrap(p.clips.first { $0.id == rightID })
        XCTAssertEqual(right.pictureEffect, fx)
        let after = try XCTUnwrap(right.timeMap)
        for t in 0..<300 {
            XCTAssertEqual(fx.amount(clock: before, elapsedTimelineTicks: 1200 + Double(t)),
                           fx.amount(clock: after, elapsedTimelineTicks: Double(t)), accuracy: 1e-12)
        }
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
        XCTAssertEqual(fx.amount(clock: before, elapsedTimelineTicks: 1500), 0)
    }
}
