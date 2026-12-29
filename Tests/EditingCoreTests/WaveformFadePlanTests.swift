// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class WaveformFadePlanTests: XCTestCase {
    private func clip() -> Clip {
        Clip(assetID: UUID(), sourceStartTicks: 600, sourceDurationTicks: 1200, timelineStartTicks: 200)
    }

    func testLinearGainUsesAmplitudeDecibelsAndMute() throws {
        var plan = try XCTUnwrap(WaveformFadePlan(clip: clip()))
        XCTAssertEqual(plan.gainDecibels, 0)
        plan.setGain(50)
        XCTAssertEqual(plan.gainDecibels, -6.020599913279624, accuracy: 1e-12)
        plan.setGain(1)
        XCTAssertEqual(plan.gainDecibels, -40, accuracy: 1e-12)
        plan.setGain(-1)
        XCTAssertEqual(plan.gainDecibels, -Double.infinity)
        plan.setGain(101)
        XCTAssertEqual(plan.draft.gainPercent, 100)
        XCTAssertFalse(plan.hasChanges)
    }

    func testTrimmedEnvelopeRemainsAnchoredUntilApplied() throws {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 2400)
        let saved = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 2400,
                                                    gainPercent: 80, fadeInTicks: 900, fadeOutTicks: 800))
        let item = Clip(assetID: asset.id, sourceStartTicks: 600, sourceDurationTicks: 1200,
                        timelineStartTicks: 200, audioEnvelope: saved)
        var project = Project(assets: [asset], clips: [item])
        var plan = try XCTUnwrap(WaveformFadePlan(clip: item))
        XCTAssertTrue(plan.inherited)
        XCTAssertEqual(plan.draft.fadeInTicks, 300)
        XCTAssertEqual(plan.draft.fadeOutTicks, 200)
        XCTAssertEqual(try XCTUnwrap(plan.savedCurve.first).gain, 0.8 * 2 / 3, accuracy: 1e-12)
        XCTAssertEqual(try XCTUnwrap(plan.savedCurve.last).gain, 0.6, accuracy: 1e-12)
        XCTAssertEqual(plan.draftCurve.first?.gain, 0)
        plan.adjust(.fadeIn, by: 1)
        XCTAssertEqual(project.clips.first?.audioEnvelope, saved)
        XCTAssertEqual(plan.savedCurve.first?.gain, saved.gain(atExactSourceTick: 600))
        let draft = plan.draft
        try project.setAudioEnvelope(clipID: item.id, gainPercent: draft.gainPercent,
                                     fadeInTicks: draft.fadeInTicks, fadeOutTicks: draft.fadeOutTicks)
        XCTAssertEqual(project.clips.first?.audioEnvelope, draft)
        XCTAssertEqual(draft.fadeInTicks, 301)
    }

    func testPiecewiseRateMapsBothHandlesAndBendsTheRampAtRateChanges() throws {
        var item = clip()
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300))
        item.velocityPlan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        var plan = try XCTUnwrap(WaveformFadePlan(clip: item))
        XCTAssertEqual(plan.map.timelineStart, 200)
        XCTAssertEqual(plan.map.timelineEnd, 1700)
        plan.drag(.fadeIn, to: 0.9)
        XCTAssertEqual(plan.draft.fadeInTicks, 900)
        XCTAssertEqual(plan.timelineTicks(.fadeIn), 1350)
        let knot = try XCTUnwrap(plan.draftCurve.first { $0.fraction == 0.8 })
        XCTAssertEqual(knot.gain, 2.0 / 3.0, accuracy: 1e-12)
        plan.drag(.fadeOut, to: 0.95)
        XCTAssertEqual(plan.draft.fadeOutTicks, 150)
        XCTAssertEqual(plan.timelineTicks(.fadeOut), 75)
        plan.drag(.fadeOut, to: 0)
        XCTAssertEqual(plan.draft.fadeOutTicks, 300)
        XCTAssertEqual(plan.fraction(.fadeIn), plan.fraction(.fadeOut))
        plan.drag(.fadeIn, to: 0.4)
        XCTAssertEqual(plan.draft.fadeInTicks, 300)
        XCTAssertEqual(plan.fraction(.fadeIn), 0.4)
    }

    func testSubTimelineTickAdjustmentsSurviveSamePositionDrag() throws {
        var item = clip()
        item.playbackSpeed = .quadruple
        var plan = try XCTUnwrap(WaveformFadePlan(clip: item))
        plan.adjust(.fadeIn, by: 401)
        plan.drag(.fadeIn, to: plan.fraction(.fadeIn))
        XCTAssertEqual(plan.draft.fadeInTicks, 401)
        XCTAssertEqual(plan.timelineTicks(.fadeIn), 100)
        plan.adjust(.fadeOut, by: 1)
        XCTAssertEqual(plan.draft.fadeOutTicks, 1)
        XCTAssertEqual(plan.timelineTicks(.fadeOut), 1)
        plan.adjust(.fadeIn, by: -400)
        XCTAssertEqual(plan.timelineTicks(.fadeIn), 0)
        XCTAssertEqual(plan.draft.fadeInTicks, 1)
    }

    func testRejectsInvalidMappingAndUnrepresentableGestures() throws {
        var item = clip()
        item.reversed = true
        XCTAssertNil(WaveformFadePlan(clip: item))
        item.reversed = false
        item.timelineStartTicks = .max
        XCTAssertNil(WaveformFadePlan(clip: item))
        var plan = try XCTUnwrap(WaveformFadePlan(clip: clip()))
        plan.drag(.fadeIn, to: .nan)
        plan.drag(.fadeOut, to: -.infinity)
        XCTAssertFalse(plan.hasChanges)
        plan.drag(.fadeIn, to: 1.5)
        XCTAssertEqual(plan.maximum(.fadeOut), 0)
        plan.drag(.fadeIn, to: -1)
        XCTAssertFalse(plan.hasChanges)
        plan.drag(.fadeOut, to: -1)
        XCTAssertEqual(plan.draft.fadeOutTicks, 1200)
        plan.drag(.fadeOut, to: 2)
        XCTAssertFalse(plan.hasChanges)
    }

    func testEntireSelectionWithinSavedFadeAndInvalidAnchor() throws {
        var item = clip()
        item.audioEnvelope = try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 2400,
                                                             gainPercent: 100, fadeInTicks: 2400, fadeOutTicks: 0))
        let plan = try XCTUnwrap(WaveformFadePlan(clip: item))
        XCTAssertEqual(plan.length(.fadeIn), 1200)
        XCTAssertEqual(plan.maximum(.fadeOut), 0)
        XCTAssertEqual(plan.savedCurve.map(\.gain), [0.25, 0.75])
        XCTAssertEqual(plan.draftCurve.map(\.gain), [0, 1])
        item.sourceStartTicks = 1201
        XCTAssertNil(WaveformFadePlan(clip: item))
    }

    func testOriginAndNudgeArithmeticKeepOneTickAtInt64Limits() throws {
        let item = Clip(assetID: UUID(), sourceStartTicks: .max - 8, sourceDurationTicks: 8,
                        timelineStartTicks: .max - 8)
        var plan = try XCTUnwrap(WaveformFadePlan(clip: item))
        plan.drag(.fadeIn, to: 0.125)
        plan.drag(.fadeOut, to: 0.875)
        XCTAssertEqual(plan.draft.fadeInTicks, 1)
        XCTAssertEqual(plan.draft.fadeOutTicks, 1)
        XCTAssertEqual(plan.timelineTicks(.fadeIn), 1)
        plan.adjust(.fadeIn, by: .max)
        XCTAssertEqual(plan.draft.fadeInTicks, 7)
        plan.adjust(.fadeOut, by: .min)
        XCTAssertEqual(plan.draft.fadeOutTicks, 0)
    }
}
