// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class EditingDirectorTests: XCTestCase {
    private struct Fixture {
        let asset: MediaAsset
        let clip: Clip
        let scope: DirectorScope
        let evidence: DirectorEvidence
    }

    private func fixture(seconds: Int = 90, caption: Bool = false, known: Bool = true,
                         quality: Bool = true, beats: [Int64] = [],
                         cuts: [DirectorRange] = []) throws -> Fixture {
        let start: Int64 = 4801
        let duration = Int64(seconds * 600)
        let cues = caption ? [
            CaptionCue(startTicks: start + 1500, durationTicks: 1500, text: "Synthetic timed utterance")
        ] : []
        let asset = MediaAsset(filename: "synthetic.mp4", kind: .video,
                               durationTicks: start + duration, captionCues: cues)
        let clip = Clip(assetID: asset.id, sourceStartTicks: start, sourceDurationTicks: duration,
                        timelineStartTicks: 1800)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        let rows = (0..<(seconds * 4)).map { i in
            HighlightSample(time: Double(i) / 4 + 0.125,
                            audioRMS: known ? 0.08 : nil, sceneActivity: known ? 0.06 : nil)
        }
        let tape = try XCTUnwrap(EvidenceTape(duration: Double(seconds), samples: rows))
        let metrics = quality ? (0..<(seconds * 2)).compactMap { i in
            DirectorVisualSample(tick: start + Int64(i * 300 + 150),
                                 clippedLumaFraction: 0.05, lumaSpread: 0.5)
        } : []
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: cues,
                                                       beats: beats, discontinuities: cuts, quality: metrics))
        return Fixture(asset: asset, clip: clip, scope: scope, evidence: evidence)
    }

    func testMatteCompanionPreservedWithoutBlockingEvidence() throws {
        let f = try fixture(seconds: 20)
        let matte = MediaAsset(filename: "owned-matte.mov", kind: .subjectMatte, durationTicks: f.clip.sourceDurationTicks)
        var original = f.clip
        original.subjectMatte = try XCTUnwrap(SubjectMatte(assetID: matte.id, sourceStartTicks: original.sourceStartTicks,
                                                           sourceDurationTicks: original.sourceDurationTicks))
        let base = Project(assets: [f.asset, matte], clips: [original])
        try base.validate()
        XCTAssertEqual(DirectorScope(asset: f.asset, clip: original), f.scope)
        let draft = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds15)
        XCTAssertFalse(draft.shots.isEmpty)
        // Recreate the previous standalone graph; dropping the companion is not a valid proposal.
        var old = original
        old.sourceStartTicks = draft.shots[0].range.start
        old.sourceDurationTicks = draft.shots[0].range.duration
        old.timelineStartTicks = 0
        XCTAssertThrowsError(try Project(assets: [f.asset], clips: [old]).validate()) {
            XCTAssertEqual($0 as? TimelineError, .invalidSubjectMatte)
        }
        XCTAssertThrowsError(try draft.montageProject(asset: f.asset, original: original, canvasWidth: 320, canvasHeight: 180)) {
            XCTAssertEqual($0 as? DirectorError, .missingSubjectMatte)
        }
        var wrong = matte
        wrong.durationTicks += 1
        XCTAssertThrowsError(try draft.montageProject(asset: f.asset, original: original,
            canvasWidth: 320, canvasHeight: 180, matteAsset: wrong))
        let montage = try draft.montageProject(asset: f.asset, original: original, canvasWidth: 320, canvasHeight: 180, matteAsset: matte)
        XCTAssertEqual(montage.assets, [f.asset, matte])
        XCTAssertTrue(montage.clips.allSatisfy { $0.subjectMatte == original.subjectMatte })
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(montage)), montage)
        XCTAssertNoThrow(try draft.montageProject(asset: f.asset, original: f.clip, canvasWidth: 320, canvasHeight: 180))
    }

    func testExact15_30_60AndDeterminism() throws {
        let f = try fixture()
        for target in DirectorBudget.allCases {
            let a = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: target)
            let b = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: target)
            XCTAssertEqual(a, b)
            XCTAssertEqual(a.durationTicks, target.ticks)
            XCTAssertEqual(a.shortfallTicks, 0)
            XCTAssertTrue(zip(a.shots, a.shots.dropFirst()).allSatisfy { $0.0.range.end <= $0.1.range.start })
            XCTAssertTrue(a.shots.allSatisfy { f.scope.range.contains($0.range) && $0.reasons.contains(.visualQuality) })
            XCTAssertLessThanOrEqual(a.alternatives.count, 64)
        }
    }

    func testRealCaptionBoundaryProtectedAndNoInferredSpeech() throws {
        let f = try fixture(seconds: 20, caption: true)
        let draft = try EditingDirector.plan(evidence: f.evidence, mode: .talkingVideo, budget: .seconds15)
        let cue = try XCTUnwrap(f.evidence.speech.first)
        XCTAssertTrue(draft.shots.contains { $0.range.contains(cue) })
        XCTAssertTrue(draft.shots.allSatisfy { $0.reasons.contains(.captionedSpeech) })
        XCTAssertLessThan(draft.durationTicks, draft.budget.ticks)
        let absent = try fixture(seconds: 20, quality: false)
        XCTAssertTrue(try EditingDirector.plan(evidence: absent.evidence, mode: .talkingVideo,
                                               budget: .seconds15).shots.isEmpty)
    }

    func testUnknownIsNotZeroAndNoFiller() throws {
        let f = try fixture(seconds: 20, known: false, quality: false)
        for mode in DirectorMode.allCases {
            let draft = try EditingDirector.plan(evidence: f.evidence, mode: mode, budget: .seconds60)
            XCTAssertTrue(draft.shots.isEmpty)
            XCTAssertEqual(draft.shortfallTicks, 36_000)
        }
        let audio = try XCTUnwrap(f.evidence.coverage.first { $0.channel == .audioEnergy })
        XCTAssertEqual(audio.observedBins, 0)
        XCTAssertEqual(audio.unknown, [f.scope.range])
        let zero = try XCTUnwrap(EvidenceTape(duration: 20, samples: [.init(time: 0.125, audioRMS: 0)]))
        let observed = try XCTUnwrap(DirectorEvidence(scope: f.scope, tape: zero, captions: []))
        XCTAssertEqual(observed.coverage.first { $0.channel == .audioEnergy }?.observedBins, 1)
        XCTAssertTrue(try EditingDirector.plan(evidence: observed, mode: .gamingHighlights,
                                               budget: .seconds15).shots.isEmpty)
    }

    func testGamingKeepsEntireExistingCorroboratedEventContext() throws {
        let f = try fixture(seconds: 40, known: false, quality: false)
        let samples = (0..<160).map { i in
            HighlightSample(time: Double(i)*0.25 + 0.125,
                            audioRMS: i == 40 ? 0.9 : 0.08,
                            sceneActivity: i == 40 ? 0.9 : 0.10)
        }
        let tape = try XCTUnwrap(EvidenceTape(duration: 40, samples: samples))
        let hit = try XCTUnwrap(HighlightRanker.suggestions(from: samples, duration: 40).first)
        let context = try XCTUnwrap(DirectorRange(
            start: try XCTUnwrap(f.scope.tick(hit.start, endpoint: true)),
            end: try XCTUnwrap(f.scope.tick(hit.end, endpoint: true))))
        let e = try XCTUnwrap(DirectorEvidence(scope: f.scope, tape: tape, captions: []))
        let draft = try EditingDirector.plan(evidence: e, mode: .gamingHighlights, budget: .seconds15)
        XCTAssertTrue(draft.shots.contains { $0.reasons.contains(.corroboratedActivity) && $0.range.contains(context) },
                      "rhythmic cut removed the existing event lead-in or follow-through")
        XCTAssertTrue(draft.shots.allSatisfy {
            !(context.start < $0.range.start && $0.range.start < context.end) &&
            !(context.start < $0.range.end && $0.range.end < context.end)
        })
        XCTAssertEqual(draft.shots.filter { $0.reasons.contains(.eventAnchor) }.count, 1)
        let excluded = try EditingDirector.plan(evidence: e, mode: .gamingHighlights, budget: .seconds15,
                                                selection: .init(excluded: [context]))
        XCTAssertFalse(excluded.shots.contains { $0.range.overlaps(context) })
        XCTAssertFalse(excluded.shots.contains { $0.reasons.contains(.eventAnchor) })
        let eventPinned = try EditingDirector.plan(evidence: e, mode: .gamingHighlights, budget: .seconds15,
                                                   selection: .init(pinned: [context]))
        XCTAssertTrue(eventPinned.shots.contains { $0.range == context && $0.reasons.contains(.userPinned) })
        XCTAssertFalse(eventPinned.shots.contains { $0.reasons.contains(.eventAnchor) })
        let pin = try XCTUnwrap(DirectorRange(start: f.scope.range.end - 7200, end: f.scope.range.end))
        let pinned = try EditingDirector.plan(evidence: e, mode: .gamingHighlights, budget: .seconds15,
                                              selection: .init(pinned: [pin]))
        XCTAssertTrue(pinned.shots.contains { $0.range == pin && $0.reasons.contains(.userPinned) })
        XCTAssertFalse(pinned.shots.contains { $0.reasons.contains(.eventAnchor) },
                       "automatic anchor must not override explicit manual capacity")
        XCTAssertLessThanOrEqual(pinned.durationTicks, pinned.budget.ticks)
    }

    func testAdjacentEventContextsRemainSeparateAndFitBudget() throws {
        var adjoining: [DirectorRange] = []
        for index in 0..<4 {
            let start: Int64 = Int64(index) * 3000
            let end: Int64 = start + 3000
            let range: DirectorRange = try XCTUnwrap(DirectorRange(start: start, end: end))
            adjoining.append(range)
        }
        let contexts: [DirectorRange] = DirectorEvidence.union(adjoining, mergeTouching: false)
        XCTAssertEqual(contexts, adjoining)
        let durations: [Int64] = contexts.map { range in range.duration }
        let scores: [Double] = [0.8, 0.7, 0.6, 0.5]
        let selected: [Int] = EditingDirector.selectBudget(durations: durations, scores: scores,
                                                            budgetTicks: 9000, requiredIndex: 0)
        XCTAssertEqual(selected.count, 3)
    }

    func testRequiredEventWinsOverExactFillAndUsesCompatibleFill() {
        // Five ordinary three-second shots can fill 15s, but preserving
        // the five-second event + three ordinary shots gives 14s.
        let durations: [Int64] = [3000, 1800, 1800, 1800, 1800, 1800]
        let scores: [Double] = [0.8, 0.1, 0.1, 0.1, 0.1, 0.1]
        let plain = EditingDirector.selectBudget(durations: durations, scores: scores, budgetTicks: 9000)
        XCTAssertFalse(plain.contains(0))
        XCTAssertEqual(plain.reduce(0) { $0 + durations[$1] }, 9000)
        let anchored = EditingDirector.selectBudget(durations: durations, scores: scores, budgetTicks: 9000, requiredIndex: 0)
        XCTAssertTrue(anchored.contains(0))
        XCTAssertEqual(anchored.reduce(0) { $0 + durations[$1] }, 8400)
        let extended = durations + [600]
        let exact = EditingDirector.selectBudget(durations: extended, scores: scores + [0.1],
                                                  budgetTicks: 9000, requiredIndex: 0)
        XCTAssertTrue(exact.contains(0))
        XCTAssertEqual(exact.reduce(0) { $0 + extended[$1] }, 9000)
        XCTAssertTrue(EditingDirector.selectBudget(durations: durations, scores: scores,
                                                    budgetTicks: 2999, requiredIndex: 0).isEmpty)
    }

    func testReservedEventBudgetAgainstIndependentSubsetEnumeration() {
        // 64 deterministic fixture families, each checked against every
        // subset of six intervals. This oracle does not call either planner.
        for fixture in 0..<64 {
            var durations: [Int64] = []
            var scores: [Double] = []
            for i in 0..<6 {
                let seed: Int = (fixture >> i) + i * 3
                let duration: Int64 = Int64(1 + seed % 7)
                let scoreSeed: Int = (fixture + i * 17) % 99 + 1
                durations.append(duration)
                scores.append(Double(scoreSeed) / 100.0)
            }
            let budget = Int64(1 + fixture % 20)
            let required = fixture % 6
            var best: Int64 = 0
            for mask in 0..<64 where mask & (1 << required) != 0 {
                var total: Int64 = 0
                for i in 0..<6 where mask & (1 << i) != 0 { total += durations[i] }
                if total <= budget { best = max(best, total) }
            }
            let result = EditingDirector.selectBudget(durations: durations, scores: scores,
                                                       budgetTicks: budget, requiredIndex: required)
            guard result.allSatisfy({ durations.indices.contains($0) }) else {
                XCTFail("invalid selection index in fixture \(fixture)")
                continue
            }
            XCTAssertEqual(Set(result).count, result.count)
            XCTAssertEqual(result.reduce(Int64.zero) { $0 + durations[$1] }, best,
                           "reserved maximum fill fixture \(fixture)")
            XCTAssertEqual(result.contains(required), durations[required] <= budget)
        }
    }

    func testUncorroboratedTextIsNotGameEvent() throws {
        let f = try fixture(seconds: 20, known: false, quality: false)
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: [.init(time: 5.125, textEvidence: 1)]))
        let e = try XCTUnwrap(DirectorEvidence(scope: f.scope, tape: tape, captions: []))
        XCTAssertTrue(try EditingDirector.plan(evidence: e, mode: .gamingHighlights, budget: .seconds15).shots.isEmpty)
    }

    func testPinsExcludeTouchingAndReplacementPersists() throws {
        let f = try fixture(seconds: 60)
        let base = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds15)
        let first = try XCTUnwrap(base.shots.first)
        let alternative = try XCTUnwrap(base.alternatives.first { a in !base.shots.contains(a) })
        let replaced = try EditingDirector.replacing(first.range, with: alternative.range, in: base)
        XCTAssertTrue(replaced.selection.pinned.contains(alternative.range))
        XCTAssertTrue(replaced.selection.excluded.contains(first.range))
        XCTAssertEqual(replaced.durationTicks, base.durationTicks)
        let next = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds15,
                                            selection: replaced.selection)
        XCTAssertTrue(next.shots.contains { $0.range == alternative.range && $0.reasons.contains(.userPinned) })
        XCTAssertFalse(next.shots.contains { $0.range.overlaps(first.range) })
        let expires = try XCTUnwrap(alternative.range.end < f.scope.range.end ?
            DirectorRange(start: alternative.range.end, end: alternative.range.end + 1) :
            DirectorRange(start: alternative.range.start - 1, end: alternative.range.start))
        var adjacent = replaced.selection
        adjacent.excluded.insert(expires)
        XCTAssertTrue(try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic,
            budget: .seconds15, selection: adjacent).shots.contains { $0.range == alternative.range })
        var conflict = replaced.selection
        conflict.excluded.insert(alternative.range)
        XCTAssertThrowsError(try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic,
                                                       budget: .seconds15, selection: conflict))
    }

    func testKnownShortageAndOversizedPinFailClosed() throws {
        let f = try fixture(seconds: 7)
        let draft = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds60)
        XCTAssertEqual(draft.durationTicks, 4200)
        XCTAssertEqual(draft.shortfallTicks, 31_800)
        let long = try fixture(seconds: 30)
        let pin = try XCTUnwrap(DirectorRange(start: long.scope.range.start,
                                              end: long.scope.range.start + 9001))
        XCTAssertThrowsError(try EditingDirector.plan(evidence: long.evidence, mode: .cinematicMusic,
            budget: .seconds15, selection: .init(pinned: [pin])))
    }

    func testObservedBeatAndBracketNeverCutInsideProtectedSpeech() throws {
        let start: Int64 = 4801
        let bracket = try XCTUnwrap(DirectorRange(start: start + 6000, end: start + 6120))
        let f = try fixture(seconds: 30, caption: true, beats: [start+1740,start+3060,start+6180],
                            cuts: [bracket])
        let draft = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds30)
        for shot in draft.shots {
            XCTAssertFalse(f.evidence.speech.contains { $0.start < shot.range.start && shot.range.start < $0.end })
            XCTAssertFalse(f.evidence.speech.contains { $0.start < shot.range.end && shot.range.end < $0.end })
            XCTAssertFalse(bracket.start < shot.range.start && shot.range.start < bracket.end)
            XCTAssertFalse(bracket.start < shot.range.end && shot.range.end < bracket.end)
        }
        XCTAssertFalse(draft.shots.isEmpty)
        let boundaries = Set(draft.alternatives.flatMap { [$0.range.start, $0.range.end] })
        XCTAssertTrue(boundaries.contains(start+3060), "observed source beat never selected")
        XCTAssertTrue(boundaries.contains(bracket.end), "measured transition bracket not used")
        let insideSpeech = try XCTUnwrap(DirectorRange(start: start+1800, end: start+2400))
        XCTAssertThrowsError(try EditingDirector.plan(evidence: f.evidence, mode: .talkingVideo, budget: .seconds15,
                                                       selection: .init(pinned: [insideSpeech])))
    }

    func testDuplicateVisualMeasurementDoesNotQualify() throws {
        let f = try fixture(seconds: 9, known: false, quality: false)
        let sample = try XCTUnwrap(DirectorVisualSample(tick: f.scope.range.start+150,
                                                         clippedLumaFraction: 0, lumaSpread: 0.8))
        let e = try XCTUnwrap(DirectorEvidence(scope: f.scope,tape: f.evidence.tape,captions:[],quality:[sample,sample]))
        XCTAssertEqual(e.quality.count, 1)
        XCTAssertTrue(try EditingDirector.plan(evidence: e, mode: .cinematicMusic, budget: .seconds15).shots.isEmpty)
    }

    func testFillExactWhenFeasibleDespiteHighSingleScore() {
        let selected = EditingDirector.selectBudget(durations: [8400,4800,4200], scores: [0.9,0.2,0.2], budgetTicks: 9000)
        XCTAssertEqual(selected, [1,2])
    }

    func testEditableProjectHasExactSourceAndSingleHistoryTransaction() throws {
        let f = try fixture(seconds: 30)
        let original = Project(assets: [f.asset], clips: [f.clip], canvasWidth: 320, canvasHeight: 180)
        let draft = try EditingDirector.plan(evidence: f.evidence, mode: .cinematicMusic, budget: .seconds15)
        let proposal = try draft.montageProject(asset: f.asset, original: f.clip, canvasWidth: 320, canvasHeight: 180)
        XCTAssertEqual(proposal.assets, original.assets)
        XCTAssertEqual(proposal.clips.map(\.sourceStartTicks), draft.shots.map(\.range.start))
        var cursor: Int64 = 0
        for clip in proposal.clips {
            XCTAssertEqual(clip.timelineStartTicks, cursor)
            cursor += clip.sourceDurationTicks
        }
        XCTAssertEqual(cursor, draft.durationTicks)
        var history = try ProjectHistory(original)
        try history.edit { $0 = proposal }
        history.undo()
        XCTAssertEqual(history.current, original)
        history.redo()
        XCTAssertEqual(history.current, proposal)
        var stale = f.clip; stale.sourceStartTicks += 1
        XCTAssertThrowsError(try draft.montageProject(asset: f.asset, original: stale,
                                                      canvasWidth: 320, canvasHeight: 180))
    }

    func testFineAudioProjectionDoesNotFillMissingOrDuplicateBins() throws {
        let fine = (0..<10).map { HighlightSample(time: Double($0)*0.02+0.01, audioRMS: 0.5) }
        let coarse = DirectorAudioProjection.coarse(from: fine, durationTicks: 120)
        XCTAssertEqual(coarse.count, 2)
        XCTAssertEqual(try XCTUnwrap(coarse.first).audioRMS, 0.5)
        XCTAssertEqual(try XCTUnwrap(coarse.last).time, 0.15)
        var missing = fine; missing.remove(at: 2)
        XCTAssertEqual(DirectorAudioProjection.coarse(from: missing, durationTicks: 120).count, 1)
        XCTAssertEqual(DirectorAudioProjection.coarse(from: fine + [fine[1]], durationTicks: 120).count, 1)
        var offCenter = fine
        offCenter[0] = .init(time: 0.0001, audioRMS: 0.5)
        XCTAssertEqual(DirectorAudioProjection.coarse(from: offCenter, durationTicks: 120).count, 1)
        let partial = Array(fine.prefix(5)) + [
            .init(time: 66.0/600, audioRMS: 1), .init(time: 75.0/600, audioRMS: 0)
        ]
        let partialResult = DirectorAudioProjection.coarse(from: partial, durationTicks: 78)
        XCTAssertEqual(partialResult.count, 2)
        let last = try XCTUnwrap(partialResult.last)
        XCTAssertEqual(last.time, 69.0/600, accuracy: 1e-10)
        XCTAssertEqual(try XCTUnwrap(last.audioRMS), sqrt(12.0/18), accuracy: 1e-10)
        XCTAssertEqual(DirectorAudioProjection.coarse(from: Array(partial.dropLast()), durationTicks: 78).count, 1)
    }

    func testCancellationAndNearMaxTick() async throws {
        let f = try fixture(seconds: 30)
        let evidence = f.evidence
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try EditingDirector.plan(evidence: evidence, mode: .cinematicMusic, budget: .seconds15)
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled planner published a proposal") }
        catch is CancellationError {}
        let asset = MediaAsset(filename: "large-time.mp4", kind: .video, durationTicks: Int64.max)
        let clip = Clip(assetID: asset.id, sourceStartTicks: Int64.max-9000, sourceDurationTicks: 9000)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        XCTAssertEqual(scope.tick(15, endpoint: true), Int64.max)
        XCTAssertNil(scope.tick(15))
    }
}
