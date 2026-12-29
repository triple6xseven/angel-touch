// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class ClipAudioExportPlanTests: XCTestCase {
    private let asset = MediaAsset(filename: "sound.wav", kind: .audio, durationTicks: 3_600)

    private func plan(_ clip: Clip, gain: Int = 100, fadeIn: Int64 = 0, fadeOut: Int64 = 0,
                      changed: Bool = false) throws -> ClipAudioExportPlan {
        try ClipAudioExportPlan(asset: asset, clip: clip, gainPercent: gain, fadeIn: fadeIn,
                                fadeOut: fadeOut, changed: changed)
    }

    private func clip() -> Clip {
        Clip(assetID: asset.id, sourceStartTicks: 600, sourceDurationTicks: 1_200,
             timelineStartTicks: 4_800, track: 3)
    }

    func testOffsetResetsButInheritedSourceEnvelopeSurvives() throws {
        var item = clip()
        item.audioEnvelope = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 2_400,
                                                            gainPercent: 70, fadeInTicks: 900, fadeOutTicks: 800))
        let result = try plan(item, gain: 0, fadeIn: 100)
        var expected = item
        expected.timelineStartTicks = 0
        XCTAssertEqual(result.project.clips, [expected])
        XCTAssertEqual(result.project.assets, [asset])
        XCTAssertEqual(result.durationTicks, 1_200)
        XCTAssertEqual(result.frames, 96_000)
        XCTAssertEqual(result.payload, 768_000)
        XCTAssertEqual(item.timelineStartTicks, 4_800)
    }

    func testDraftGainFadesAndResetAffectOnlyCopy() throws {
        let item = clip()
        let edited = try plan(item, gain: 40, fadeIn: 300, fadeOut: 1, changed: true)
        let updated = try XCTUnwrap(edited.project.clips.first)
        let envelope = try XCTUnwrap(updated.audioEnvelope)
        XCTAssertEqual(envelope.sourceStartTicks, 600)
        XCTAssertEqual(envelope.sourceEndTicks, 1_800)
        XCTAssertEqual(envelope.gainPercent, 40)
        XCTAssertEqual(envelope.fadeInTicks, 300)
        XCTAssertEqual(envelope.fadeOutTicks, 1)
        XCTAssertNil(item.audioEnvelope)
        XCTAssertNil(try plan(updated, changed: true).project.clips[0].audioEnvelope)
        XCTAssertEqual(try plan(updated, gain: 0, changed: true).project.clips[0].audioEnvelope?.gainPercent, 0)
    }

    func testExactFramesForConstantAndPiecewiseRates() throws {
        var item = clip()
        item.playbackSpeed = .double
        XCTAssertEqual(try plan(item).frames, 48_000)
        item.playbackSpeed = .quarter
        XCTAssertEqual(try plan(item).frames, 384_000)
        item.playbackSpeed = nil
        let first = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1_200))
        let second = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        item.velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [first, second]))
        let result = try plan(item)
        XCTAssertEqual(result.frames, 120_000)
        XCTAssertEqual(result.project.clips[0].velocityPlan, item.velocityPlan)
    }

    func testRejectsStaleSourceInvalidDraftOrGeometryBeforeRebasing() {
        var item = clip()
        XCTAssertThrowsError(try plan(item, gain: 101, changed: true))
        XCTAssertThrowsError(try plan(item, fadeIn: 600, fadeOut: 601, changed: true))
        item.reversed = true
        XCTAssertThrowsError(try plan(item))
        item = clip()
        item.timelineStartTicks = .max
        XCTAssertThrowsError(try plan(item))
        item = clip()
        item.sourceStartTicks = 3_500
        XCTAssertThrowsError(try plan(item))
        item = clip()
        item.assetID = UUID()
        XCTAssertThrowsError(try plan(item))
        var image = asset
        image.kind = .image
        XCTAssertThrowsError(try ClipAudioExportPlan(asset: image, clip: clip(), gainPercent: 100,
                                                     fadeIn: 0, fadeOut: 0, changed: false))
    }

    func testFileLimitBeforeMultiplicationIncludesSlowMotionAndHeader() throws {
        let limit = (AudioFilePlan.maximumFileBytes - 44) / 640
        var media = asset
        media.durationTicks = .max
        func make(_ ticks: Int64, speed: PlaybackSpeed? = nil) throws -> ClipAudioExportPlan {
            let item = Clip(assetID: media.id, sourceDurationTicks: ticks, playbackSpeed: speed)
            return try ClipAudioExportPlan(asset: media, clip: item, gainPercent: 100,
                                           fadeIn: 0, fadeOut: 0, changed: false)
        }
        XCTAssertEqual(try make(limit).payload, limit * 640)
        XCTAssertThrowsError(try make(limit + 1))
        XCTAssertThrowsError(try make(limit / 4 + 1, speed: .quarter))
        XCTAssertThrowsError(try make(.max))
    }

    func testOnlyEmptyEditsMayBeFilled() throws {
        let coverage = try ClipAudioExportPlan.Coverage(plan: plan(clip()),
                                                       intervals: [700..<800, 200..<500, 500..<600])
        XCTAssertTrue(coverage.allowsSilence(from: 0, to: 200))
        XCTAssertTrue(coverage.allowsSilence(from: 600, to: 700))
        XCTAssertTrue(coverage.allowsSilence(from: 800, to: 96_000))
        XCTAssertFalse(coverage.allowsSilence(from: 199, to: 201))
        XCTAssertFalse(coverage.allowsSilence(from: 599, to: 700))
        XCTAssertFalse(coverage.allowsSilence(from: 600, to: 701))
        XCTAssertFalse(coverage.allowsSilence(from: 800, to: 799))
        XCTAssertFalse(coverage.allowsSilence(from: 800, to: 96_001))
    }

    func testRejectsMissingOverlapAndOutOfBoundsCoverage() throws {
        let source = try plan(clip())
        let invalid: [[Range<Int64>]] = [[], [0..<0], [-1..<100], [100..<201, 200..<500], [0..<96_001]]
        for intervals in invalid {
            XCTAssertThrowsError(try ClipAudioExportPlan.Coverage(plan: source, intervals: intervals))
        }
    }

    func testPrimingTailAndMissingSingleFrame() throws {
        let source = try plan(clip())
        let coverage = try ClipAudioExportPlan.Coverage(plan: source, intervals: [0..<source.frames])
        let first = try XCTUnwrap(coverage.slice(rawStart: -32, count: 100, outputStart: -10, outputEnd: 64, written: 0))
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.samples, 32..<96)
        let end = try XCTUnwrap(coverage.slice(rawStart: 95_000, count: 1_024, outputStart: 95_000,
                                               outputEnd: 96_024, written: 95_000))
        XCTAssertEqual(end.samples, 0..<1_000)
        XCTAssertNil(try coverage.slice(rawStart: -32, count: 32, outputStart: 0, outputEnd: 0, written: 0))
        XCTAssertThrowsError(try coverage.slice(rawStart: 65, count: 1, outputStart: 65, outputEnd: 66, written: 64))
        XCTAssertThrowsError(try coverage.slice(rawStart: 63, count: 1, outputStart: 63, outputEnd: 64, written: 64))
        XCTAssertThrowsError(try coverage.slice(rawStart: .max, count: 1, outputStart: .max, outputEnd: .max, written: 0))
        XCTAssertThrowsError(try coverage.slice(rawStart: 0, count: 1, outputStart: 0, outputEnd: 2, written: 0))
    }
}
