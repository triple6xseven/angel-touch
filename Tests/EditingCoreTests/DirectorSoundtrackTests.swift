// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorSoundtrackTests: XCTestCase {
    func testDirectorRejectsVariableRateEvenWhenTotalDurationIsUnitSpeed() throws {
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 1200, timelineTicks: 600))
        let plan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        XCTAssertEqual(plan.sourceDuration, plan.timelineDuration)
        XCTAssertFalse(plan.isUnitSpeed)
        let asset = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 1800)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1800, velocityPlan: plan)
        try Project(assets: [asset], clips: [clip], canvasWidth: 1920, canvasHeight: 1080).validate()
        XCTAssertNil(DirectorScope(asset: asset, clip: clip), "ordinary-speed draft must not copy an unsliced velocity curve")
    }
    private func selection(duration: Int64 = 3900) throws -> (MediaAsset, Clip, DirectorSoundtrackScope) {
        let asset = MediaAsset(filename: "diagnostic.wav", kind: .audio, durationTicks: 30_000)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 1950, sourceDurationTicks: duration,
                        timelineStartTicks: 10_000, track: 1)
        let scope = try XCTUnwrap(DirectorSoundtrackScope(asset: asset, clip: clip))
        return (asset, clip, scope)
    }

    private func rows(duration: Int64, starts: [Int] = [], missing: Set<Int> = [], level: Double = 0.02) -> [HighlightSample] {
        let count = Int((duration + 11) / 12)
        var values = [Double](repeating: level, count: count)
        for start in starts where values.indices.contains(start) {
            for i in start..<min(count, start + 3) { values[i] = 0.65 }
        }
        var result: [HighlightSample] = []
        for bin in 0..<count where !missing.contains(bin) {
            let left: Int64 = Int64(bin) * 12
            let right: Int64 = min(duration, left + 12)
            let center: Double = Double(left + right) / 1200.0
            result.append(HighlightSample(time: center, audioRMS: values[bin]))
        }
        return result
    }

    func testRealBeatIdentityAndIndependentPlacement() throws {
        let (asset, clip, scope) = try selection()
        let starts = (0..<11).filter { $0 != 4 }.map { 68 + $0 * 25 }
        let samples = rows(duration: scope.range.duration, starts: starts)
        let evidence = try XCTUnwrap(DirectorSoundtrackEvidence(scope: scope, samples: samples))
        XCTAssertEqual(evidence.status, .observedCadence)
        XCTAssertEqual(evidence.estimatedSourceBPM ?? 0, 120, accuracy: 0.5)
        XCTAssertEqual(evidence.observedBins, evidence.expectedBins)
        XCTAssertEqual(evidence.unknown, [])
        let first = try XCTUnwrap(evidence.markers.first)
        XCTAssertEqual(first.sourceTick, 2772)
        XCTAssertGreaterThan(first.strength, 0)
        let missing: Int64 = 1950 + Int64(68 + 4 * 25) * 12 + 6
        XCTAssertFalse(evidence.markers.contains { $0.sourceTick == missing })
        XCTAssertEqual(evidence.markers.count, starts.count)
        let projected = try XCTUnwrap(evidence.project(asset: asset, clip: clip, draftPlacementTicks: 600, appendOriginTicks: 4200))
        let mark = try XCTUnwrap(projected.beats.first)
        XCTAssertEqual(mark.source, first)
        XCTAssertEqual(mark.draftTick, 1422)
        XCTAssertEqual(mark.projectTick, 5622)
        XCTAssertEqual(projected.proposedClip.timelineStartTicks, 600)
        XCTAssertEqual(projected.proposedClip.sourceStartTicks, 1950)
        XCTAssertEqual(projected.proposedClip.sourceDurationTicks, 3900)
        var moved = clip
        moved.timelineStartTicks = 20_000
        XCTAssertEqual(DirectorSoundtrackScope(asset: asset, clip: moved), scope)
        let movedProjection = try XCTUnwrap(evidence.project(asset: asset, clip: moved, draftPlacementTicks: 900))
        XCTAssertEqual(movedProjection.beats.first?.draftTick, 1722)
        XCTAssertEqual(movedProjection.beats.first?.source, first)
        moved.sourceDurationTicks -= 12
        XCTAssertNil(evidence.project(asset: asset, clip: moved, draftPlacementTicks: 900))
        XCTAssertNil(evidence.project(asset: asset, clip: clip, draftPlacementTicks: -1))
        XCTAssertNil(evidence.project(asset: asset, clip: clip, draftPlacementTicks: 600, appendOriginTicks: .max))
    }

    func testMissingBinsAndPartialLastBinAreExplicit() throws {
        let (_, _, scope) = try selection(duration: 25)
        let measured = rows(duration: 25, missing: [1])
        let tape = try XCTUnwrap(DirectorSoundtrackEvidence(scope: scope, samples: measured))
        XCTAssertEqual(tape.expectedBins, 3)
        XCTAssertEqual(tape.observedBins, 2)
        XCTAssertEqual(tape.unknown, [try XCTUnwrap(DirectorRange(start: 1962, end: 1974))])
        XCTAssertEqual(tape.status, .noSupportedRhythm)
        XCTAssertTrue(tape.markers.isEmpty)
        let absent = try XCTUnwrap(DirectorSoundtrackEvidence(scope: scope, samples: []))
        XCTAssertEqual(absent.status, .unavailableMeasurements)
        XCTAssertEqual(absent.unknown, [scope.range])
        XCTAssertNil(DirectorSoundtrackEvidence(scope: scope, samples: measured + measured))
        XCTAssertNil(DirectorSoundtrackEvidence(scope: scope, samples: [.init(time: 0.005, audioRMS: 0.5)]))
        XCTAssertNil(DirectorSoundtrackEvidence(scope: scope, samples: [.init(time: .nan, audioRMS: 0.5)]))
    }

    func testSparseSilenceAndAmbiguousTempoDoNotInventGrid() throws {
        let (_, _, scope) = try selection(duration: 9600)
        for (starts, level) in [([Int](), 0.0), ([Int](), 0.9), ([25, 100, 200], 0.02)] {
            let evidence = try XCTUnwrap(DirectorSoundtrackEvidence(scope: scope, samples: rows(duration: 9600, starts: starts, level: level)))
            XCTAssertEqual(evidence.status, .noSupportedRhythm)
            XCTAssertTrue(evidence.markers.isEmpty)
            XCTAssertNil(evidence.estimatedSourceBPM)
        }
        let first = Array(stride(from: 25, to: 200, by: 25))
        let second = Array(stride(from: 400, through: 640, by: 40))
        let starts = first + second
        let evidence = try XCTUnwrap(DirectorSoundtrackEvidence(scope: scope, samples: rows(duration: 9600, starts: starts)))
        XCTAssertEqual(evidence.status, .observedTempoUncertain)
        XCTAssertNil(evidence.estimatedSourceBPM)
        let expected = starts.map { scope.range.start + Int64($0) * 12 + 6 }
        XCTAssertEqual(evidence.markers.map { $0.sourceTick }, expected)
    }

    func testOnlyExplicitForwardAudioSourceMaySupplySoundtrack() throws {
        let (asset, clip, _) = try selection()
        var altered = clip
        altered.reversed = true
        XCTAssertNil(DirectorSoundtrackScope(asset: asset, clip: altered))
        altered = clip
        altered.velocityPlan = try XCTUnwrap(VelocityPlan.constant(sourceTicks: clip.sourceDurationTicks, speed: nil))
        XCTAssertNil(DirectorSoundtrackScope(asset: asset, clip: altered))
        altered = clip
        altered.sourceStartTicks = Int64.max - 1
        XCTAssertNil(DirectorSoundtrackScope(asset: asset, clip: altered))
        var other = asset
        other.kind = .video
        XCTAssertNil(DirectorSoundtrackScope(asset: other, clip: clip))
    }
}
