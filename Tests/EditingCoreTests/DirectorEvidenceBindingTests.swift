// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorEvidenceBindingTests: XCTestCase {
    func testReanalysisCannotReuseObsoleteShotReasonsOrScores() throws {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 36_000)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 36_000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 60, samples: []))
        let quality = (0..<120).compactMap { i in
            DirectorVisualSample(tick: Int64(i) * 300 + 150, clippedLumaFraction: 0.02, lumaSpread: 0.5)
        }
        let original = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality))
        let same = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: Array(quality.reversed())))
        let changed = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: []))
        let degraded = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality.map {
            DirectorVisualSample(tick: $0.tick, clippedLumaFraction: 1, lumaSpread: 0)!
        }))
        XCTAssertEqual(original, same)
        XCTAssertEqual(original.scope, changed.scope)
        XCTAssertEqual(original.speech, changed.speech)
        XCTAssertEqual(original.discontinuities, changed.discontinuities)
        let audio = MediaAsset(filename: "owned.wav", kind: .audio, durationTicks: 9000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 9000, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let silent = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let projection = try XCTUnwrap(silent.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        let generated = try EditingDirector.plan(evidence: original, mode: .cinematicMusic, budget: .seconds15)
        XCTAssertFalse(generated.shots.isEmpty)
        XCTAssertTrue(generated.shots.allSatisfy { $0.reasons.contains(.visualQuality) })
        let first = try XCTUnwrap(generated.shots.first)
        let alternative = try XCTUnwrap(generated.alternatives.first { a in !generated.shots.contains(a) })
        let replaced = try EditingDirector.replacing(first.range, with: alternative.range, in: generated)
        let manual = try DirectorRhythmPlanner.reviewedCinematicBaseline(evidence: original,
            ranges: [try XCTUnwrap(DirectorRange(start: 0, end: 1800)),
                     try XCTUnwrap(DirectorRange(start: 3600, end: 5400))], budget: .seconds15)
        for baseline in [generated, replaced, manual] {
            let before = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: original, soundtrack: projection)
            XCTAssertEqual(before, try DirectorRhythmPlanner.refine(baseline: baseline, evidence: same, soundtrack: projection))
            for stale in [changed, degraded] {
                XCTAssertThrowsError(try DirectorRhythmPlanner.refine(baseline: baseline, evidence: stale, soundtrack: projection)) {
                    XCTAssertEqual($0 as? DirectorError, .staleSource)
                }
            }
        }
        let fresh = try EditingDirector.plan(evidence: changed, mode: .cinematicMusic, budget: .seconds15)
        XCTAssertTrue(fresh.shots.isEmpty)
        XCTAssertNoThrow(try DirectorRhythmPlanner.refine(baseline: fresh, evidence: changed, soundtrack: projection))
    }
}
