// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorRhythmPlannerTests: XCTestCase {
    private func range(_ start: Int64, _ duration: Int64) -> DirectorRange {
        DirectorRange(start: start, end: start + duration)!
    }
    private func shot(_ r: DirectorRange, fixed: Bool = false) -> DirectorShot {
        DirectorShot(range: r, representativeTick: r.start + r.duration / 2,
                     score: 0.7, reasons: fixed ? [.userPinned] : [.visualQuality])
    }
    private func slot(_ start: Int64, _ durations: [Int64], fixed: Bool = false) -> DirectorRhythmPlanner.Slot {
        let original = shot(range(start, durations[0]), fixed: fixed)
        let variants = durations.map { duration in
            DirectorRhythmPlanner.Variant(range: range(start, duration), visualUtility: 100 * min(duration, durations[0]),
                                          displacement: abs(duration - durations[0]))
        }
        return .init(original: original, variants: variants)
    }
    private func beats(_ times: [Int64]) -> [DirectorProjectedBeat] {
        times.map { t in
            DirectorProjectedBeat(source: .init(sourceTick: t + 400, strength: 0.7), draftTick: t, projectTick: t + 100)
        }
    }

    func testCumulativeCutTimingAndFixedPinBeatsGreedyExactFirstCut() throws {
        let a = slot(0, [2400,2100])
        let b = slot(3000, [2100])
        let c = slot(6000, [4800], fixed: true)
        let markers = beats([2100,2400,4200])
        let chosen = try XCTUnwrap(DirectorRhythmPlanner.solve(slots: [a,b,c], budget: 9000, beats: markers, pacing: .balanced))
        XCTAssertEqual(chosen.choices, [1,0,0])
        XCTAssertEqual(chosen.duration, 9000)
        XCTAssertEqual(chosen.tolerance, 120)
        XCTAssertNil(try DirectorRhythmPlanner.solve(slots: [slot(0,[2400]),b,c], budget: 9000, beats: markers, pacing: .balanced))
        let shortage = try XCTUnwrap(DirectorRhythmPlanner.solve(slots: [a,b,c], budget: 9100, beats: markers, pacing: .balanced))
        XCTAssertEqual(shortage.duration, 9000)
    }

    func testExactBudgetMaySacrificeAlignmentAndMustExposeTheTradeoff() throws {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12000)
        let input = Clip(assetID: video.id, sourceDurationTicks: 12000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: input))
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: []))
        let quality = (0..<40).compactMap { DirectorVisualSample(tick: Int64($0) * 300 + 150, clippedLumaFraction: 0.02, lumaSpread: 0.5) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: nil, quality: quality))
        let shots = [shot(range(0,2400)), shot(range(3600,2400), fixed: true), shot(range(7200,3900), fixed: true)]
        let baseline = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
            selection: .init(pinned: Set(shots.dropFirst().map(\.range))), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let audio = MediaAsset(filename: "pulse.wav", kind: .audio, durationTicks: 8700)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 8700, track: 1)
        let soundScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let markers = [Int64(2400),2700,4800].map { DirectorProjectedBeat(source: .init(sourceTick: $0, strength: 0.8), draftTick: $0, projectTick: $0) }
        let projected = DirectorSoundtrackProjection(sourceScope: soundScope, proposedClip: bed, appendOriginTicks: 0,
            draftStartTicks: 0, draftEndTicks: 8700, estimatedSourceBPM: nil, status: .observedTempoUncertain, beats: markers)
        let result = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(baseline.durationTicks, 8700)
        XCTAssertEqual(result.durationTicks, 9000)
        XCTAssertEqual(result.baselineMetrics.matchedCuts, 2)
        XCTAssertEqual(result.metrics.matchedCuts, 1)
        XCTAssertEqual(result.status, .durationTradeoff)
        let shorter = try XCTUnwrap(result.shorterBaselineAlternative())
        XCTAssertEqual(shorter.durationTicks, 8700)
        XCTAssertEqual(shorter.metrics.matchedCuts, 2)
        XCTAssertEqual(shorter.shots.map(\.range), baseline.shots.map(\.range))
        XCTAssertEqual(shorter.shortfallTicks, 300)
        XCTAssertEqual(shorter.status, .unchanged)
        XCTAssertNil(shorter.shorterBaselineAlternative())
        XCTAssertNoThrow(try shorter.reviewedMontage(videoAsset: video, originalVideo: input,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180))
    }
    func testShortPinnedShotNeverReusesOneMarkerAndToleranceIsExplicit() throws {
        let slots = [slot(0,[300]), slot(400,[1], fixed: true), slot(500,[300])]
        let result = try XCTUnwrap(DirectorRhythmPlanner.solve(slots: slots, budget: 601, beats: beats([300,301]), pacing: .energetic))
        XCTAssertEqual(result.duration, 601)
        XCTAssertEqual(result.tolerance, 0)
        XCTAssertEqual(result.choices, [0,0,0])
    }

    func testSolverRejectsOverlappingVariantEnvelopesAndDuplicateMarkers() throws {
        let a = slot(0,[400,500]), b = slot(450,[600]), c = slot(700,[600])
        XCTAssertNil(try DirectorRhythmPlanner.solve(slots: [a,b], budget: 1100, beats: beats([500]), pacing: .balanced))
        XCTAssertNil(try DirectorRhythmPlanner.solve(slots: [a,c], budget: 1100, beats: beats([400,400]), pacing: .balanced))
    }

    func testSmallDeterministicSolverMatchesIndependentEnumeration() throws {
        struct Value: Equatable {
            var fill: Int64
            var matches: Int
            var error: Int64
            var visual: Int64
            var pacing: Int64
            var displacement: Int64
            func better(than b: Value) -> Bool {
                if fill != b.fill { return fill > b.fill }
                if matches != b.matches { return matches > b.matches }
                if error != b.error { return error < b.error }
                if visual != b.visual { return visual > b.visual }
                if pacing != b.pacing { return pacing < b.pacing }
                return displacement < b.displacement
            }
        }
        for fixture in 0..<48 {
            var slots: [DirectorRhythmPlanner.Slot] = []
            for i in 0..<4 {
                let size = Int64(300 + (fixture * 19 + i * 31) % 121)
                slots.append(slot(Int64(i) * 1000, [size, size-60, size+60]))
            }
            let budget: Int64 = Int64(1200 + fixture * 9)
            let markerTicks = [Int64(350 + fixture % 20), 700, 1050, 1300]
            let markers = beats(markerTicks)
            let minimum = slots.flatMap { $0.variants }.map { $0.range.duration }.min()!
            let tolerance = min(Int64(120), (minimum-1)/2)
            let pacing: DirectorPacing = DirectorPacing.allCases[fixture % 3]
            func measure(_ choices: [Int]) -> Value? {
                var value = Value(fill: 0, matches: 0, error: 0, visual: 0, pacing: 0, displacement: 0)
                var used = Set<Int>()
                for i in choices.indices {
                    let option = slots[i].variants[choices[i]]
                    value.fill += option.range.duration
                    value.visual += option.visualUtility
                    let delta = abs(option.range.duration - pacing.preferredShotTicks)
                    value.pacing += delta
                    value.displacement += option.displacement
                    if i < choices.count-1 {
                        let nearest = markerTicks.indices.filter { j in
                            !used.contains(j) && abs(markerTicks[j] - value.fill) <= tolerance && markerTicks[j] < budget
                        }.min { x,y in
                            let a = abs(markerTicks[x]-value.fill), b = abs(markerTicks[y]-value.fill)
                            return a == b ? x < y : a < b
                        }
                        if let nearest {
                            used.insert(nearest); value.matches += 1
                            value.error += abs(markerTicks[nearest] - value.fill)
                        }
                    }
                }
                return value.fill <= budget ? value : nil
            }
            var best: Value?
            for a in 0..<3 { for b in 0..<3 { for c in 0..<3 { for d in 0..<3 {
                if let candidate = measure([a,b,c,d]), best.map({ candidate.better(than: $0) }) ?? true { best = candidate }
            } } } }
            let solution = try DirectorRhythmPlanner.solve(slots: slots, budget: budget, beats: markers, pacing: pacing)
            XCTAssertEqual(solution.flatMap { measure($0.choices) }, best, "fixture \(fixture)")
            XCTAssertEqual(solution, try DirectorRhythmPlanner.solve(slots: slots, budget: budget, beats: markers, pacing: pacing))
        }
    }

    func testReviewedDraftRefinementImprovesObservedAlignmentWithoutChangingPins() throws {
        let video = MediaAsset(filename: "synthetic.mov", kind: .video, durationTicks: 24_000)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 24_000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 40, samples: []))
        let quality = (0..<80).compactMap { i in DirectorVisualSample(tick: Int64(i)*300+150, clippedLumaFraction: 0.03, lumaSpread: 0.5) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality))
        var shots = (0..<5).map { i in shot(range(Int64(i)*3600+600, 1800), fixed: i == 4) }
        let pin = shots[4].range
        let before = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
                                   selection: .init(pinned: [pin]), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let audio = MediaAsset(filename: "diagnostic.wav", kind: .audio, durationTicks: 9000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 9000, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        var rows: [HighlightSample] = []
        for bin in 0..<750 {
            let centerTicks: Double = Double(bin * 12 + 6)
            let onset: Bool = bin >= 10 && (bin - 10) % 25 < 3
            let rms: Double = onset ? 0.8 : 0.02
            rows.append(HighlightSample(time: centerTicks / 600.0, audioRMS: rms))
        }
        let soundtrack: DirectorSoundtrackEvidence = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: rows))
        let projected: DirectorSoundtrackProjection = try XCTUnwrap(soundtrack.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        let proposal = try DirectorRhythmPlanner.refine(baseline: before, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(proposal.durationTicks, 9000)
        XCTAssertEqual(proposal.shots.last?.range, pin)
        XCTAssertEqual(proposal.cuts.count, 4)
        XCTAssertGreaterThan(proposal.metrics.matchedCuts, proposal.baselineMetrics.matchedCuts)
        let matchedSourceTicks: [Int64] = proposal.cuts.compactMap { cut in cut.marker?.source.sourceTick }
        XCTAssertEqual(proposal.metrics.matchedCuts, Set<Int64>(matchedSourceTicks).count)
        XCTAssertEqual(proposal, try DirectorRhythmPlanner.refine(baseline: before, evidence: evidence, soundtrack: projected))
        let noRhythm = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let absent = try XCTUnwrap(noRhythm.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        let unchanged = try DirectorRhythmPlanner.refine(baseline: before, evidence: evidence, soundtrack: absent)
        XCTAssertEqual(unchanged.status, .noUsableMarkers)
        XCTAssertEqual(unchanged.shots.map { $0.range }, before.shots.map { $0.range })
        // A genuine gaming context cannot be traded for timing.
        shots[0] = DirectorShot(range: shots[0].range, representativeTick: shots[0].representativeTick,
                                score: 0.9, reasons: [.corroboratedActivity, .eventAnchor])
        let protected = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
                                      selection: .init(pinned: [pin]), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let safe = try DirectorRhythmPlanner.refine(baseline: protected, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(safe.shots.first?.range, shots[0].range)
    }
    func testReviewedMontagePreservesTracksAndOneUndoAndUsesCommonAppendOrigin() throws {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12_000)
        let input = Clip(assetID: video.id, sourceDurationTicks: 12_000, timelineStartTicks: 1000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: input))
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: []))
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: []))
        let shots = [shot(range(0,1800)), shot(range(3600,1800))]
        let draft = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
                                  selection: .init(), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let audio = MediaAsset(filename: "owned.wav", kind: .audio, durationTicks: 6000)
        let bed = Clip(assetID: audio.id, sourceStartTicks: 600, sourceDurationTicks: 3000,
                       timelineStartTicks: 5000, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let soundtrack = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let projected = try XCTUnwrap(soundtrack.project(asset: audio, clip: bed, draftPlacementTicks: 600, appendOriginTicks: 13_000))
        let proposal = try DirectorRhythmPlanner.refine(baseline: draft, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(proposal.durationTicks, 3600)
        XCTAssertFalse(proposal.soundtrackCoversEntireDraft)
        XCTAssertEqual(proposal.soundtrackOverhangTicks, 0)
        let review = try proposal.reviewedMontage(videoAsset: video, originalVideo: input,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)
        XCTAssertEqual(review.project.clips.count, 3)
        XCTAssertEqual(review.project.clips.last?.sourceStartTicks, 600)
        XCTAssertEqual(review.project.clips.last?.sourceDurationTicks, 3000)
        XCTAssertEqual(review.project.clips.last?.timelineStartTicks, 600)
        XCTAssertEqual(review.project.clips.last?.track, 1)
        let boundary = try XCTUnwrap(review.boundaries.first)
        XCTAssertEqual(boundary.outgoingSourceBoundary, 1800)
        XCTAssertEqual(boundary.incomingSourceBoundary, 3600)
        XCTAssertEqual(boundary.draftTick, 1800)
        XCTAssertEqual(boundary.projectTick, 14_800)
        let current = Project(assets: [video,audio], clips: [input,bed], canvasWidth: 320, canvasHeight: 180)
        let combined = try review.appending(to: current)
        XCTAssertEqual(combined.assets, current.assets)
        XCTAssertEqual(Array(combined.clips.prefix(2)), current.clips)
        XCTAssertEqual(combined.clips[2].timelineStartTicks, 13_000)
        XCTAssertEqual(combined.clips[3].timelineStartTicks, 14_800)
        XCTAssertEqual(combined.clips[4].timelineStartTicks, 13_600)
        XCTAssertEqual(combined.clips[4].sourceStartTicks, 600)
        var history = try ProjectHistory(current)
        try history.edit { $0 = combined }
        history.undo()
        XCTAssertEqual(history.current, current)
        XCTAssertFalse(history.canUndo)
        history.redo()
        XCTAssertEqual(history.current, combined)
        var stale = current
        stale.clips[0].timelineStartTicks += 1
        XCTAssertThrowsError(try review.appending(to: stale))
        let longer = try XCTUnwrap(soundtrack.project(asset: audio, clip: bed, draftPlacementTicks: 601))
        let overhang = try DirectorRhythmPlanner.refine(baseline: draft, evidence: evidence, soundtrack: longer)
        XCTAssertEqual(overhang.soundtrackOverhangTicks, 1)
        XCTAssertThrowsError(try overhang.reviewedMontage(videoAsset: video, originalVideo: input,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)) { error in
            XCTAssertEqual(error as? DirectorRhythmMontageIssue, .soundtrackOverhang)
        }
    }
    func testPacingChangesActualBaselineShotCountWithoutAnotherScan() throws {
        let video = MediaAsset(filename: "long.mov", kind: .video, durationTicks: 72_000)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 72_000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 120, samples: []))
        let quality = (0..<240).compactMap { i in DirectorVisualSample(tick: Int64(i)*300+150, clippedLumaFraction: 0.02, lumaSpread: 0.5) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality))
        let audio = MediaAsset(filename: "quiet.wav", kind: .audio, durationTicks: 36_000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 36_000, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let rhythm = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let projected = try XCTUnwrap(rhythm.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        var counts: [Int] = []
        for pacing in [DirectorPacing.chill, .balanced, .energetic] {
            let proposal = try DirectorRhythmPlanner.plan(evidence: evidence, mode: .cinematicMusic,
                budget: .seconds60, soundtrack: projected, pacing: pacing)
            XCTAssertEqual(proposal.durationTicks, 36_000)
            XCTAssertEqual(proposal.status, .noUsableMarkers)
            counts.append(proposal.shots.count)
        }
        XCTAssertEqual(counts, [15,20,30])
    }

    func testNativeFixtureArithmeticUsingAdmittedScalarObservations() throws {
        let video = MediaAsset(filename: "diagnostic.mov", kind: .video, durationTicks: 11_400)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 11_400)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 19, samples: []))
        let quality = (0..<38).compactMap { i in DirectorVisualSample(tick: Int64(i)*300+150, clippedLumaFraction: 0, lumaSpread: 0.7) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality))
        let intervals = [range(600,3000),range(4200,3000),range(7800,3000)]
        let baseline = try DirectorRhythmPlanner.reviewedCinematicBaseline(evidence: evidence, ranges: intervals, budget: .seconds15)
        let audio = MediaAsset(filename: "diagnostic.wav", kind: .audio, durationTicks: 9600)
        let bed = Clip(assetID: audio.id, sourceStartTicks: 600, sourceDurationTicks: 8700, timelineStartTicks: 1200, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        var rows: [HighlightSample] = []
        for bin in 0..<725 {
            let elapsed = bin - 12
            let onset = elapsed >= 0 && elapsed/25 != 4 && elapsed%25 < 3
            let rms: Double = onset ? 0.6 : 0
            rows.append(.init(time: Double(bin*12+6)/600.0, audioRMS: rms))
        }
        let rhythm = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: rows))
        let projected = try XCTUnwrap(rhythm.project(asset: audio, clip: bed, draftPlacementTicks: 300, appendOriginTicks: 11_400))
        let proposal = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(proposal.durationTicks, 9000)
        XCTAssertEqual(proposal.baselineMetrics.matchedCuts, 0)
        XCTAssertEqual(proposal.metrics.matchedCuts, 2)
        XCTAssertEqual(proposal.metrics.worstAbsoluteErrorTicks, 0)
        XCTAssertTrue(proposal.shots.allSatisfy { shot in
            intervals.contains { original in original.overlaps(shot.range) }
        })
        let review = try proposal.reviewedMontage(videoAsset: video, originalVideo: clip, soundtrackAsset: audio,
            originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)
        XCTAssertEqual(review.boundaries.count, 2)
        XCTAssertTrue(review.boundaries.allSatisfy { $0.observedSoundtrackMarker != nil })
    }
    func testPacingPreferenceActuallyFlipsEqualFillAndEqualEvidenceChoice() throws {
        let original: [Int64] = [600,2300,1500]
        let alternative: [Int64] = [720,2480,1200]
        var slots: [DirectorRhythmPlanner.Slot] = []
        for i in 0..<3 {
            let start = Int64(i)*5000
            let a = range(start,original[i]), b = range(start,alternative[i])
            slots.append(.init(original: shot(a), variants: [
                .init(range: a, visualUtility: 1000, displacement: 0),
                .init(range: b, visualUtility: 1000, displacement: 0)
            ]))
        }
        let chill = try XCTUnwrap(DirectorRhythmPlanner.solve(slots: slots, budget: 4400, beats: [], pacing: .chill))
        let energetic = try XCTUnwrap(DirectorRhythmPlanner.solve(slots: slots, budget: 4400, beats: [], pacing: .energetic))
        XCTAssertEqual(chill.choices, [0,0,0])
        XCTAssertEqual(energetic.choices, [1,1,1])
    }

    func testStaleCaptionAndMalformedBaselineFailBeforeTimingSearch() throws {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12_000)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 12_000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: []))
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape,
            captions: [.init(startTicks: 2300, durationTicks: 200, text: "Edited cue")]))
        let shots = [shot(range(600,1800)), shot(range(3600,1800))]
        let stale = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
                                  selection: .init(), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let audio = MediaAsset(filename: "owned.wav", kind: .audio, durationTicks: 6000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 6000, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let rhythm = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let projected = try XCTUnwrap(rhythm.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        XCTAssertThrowsError(try DirectorRhythmPlanner.refine(baseline: stale, evidence: evidence, soundtrack: projected))
        let huge = shot(DirectorRange(start: 0,end: Int64.max)!)
        let malformed = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
                                      selection: .init(), alternatives: [huge], shots: [huge,huge], evidenceSnapshot: evidence)
        XCTAssertThrowsError(try DirectorRhythmPlanner.refine(baseline: malformed, evidence: evidence, soundtrack: projected))
    }

    func testSafeVariantsDoNotLoseVisualEvidenceSupportingBaselineReason() throws {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 3600)
        let clip = Clip(assetID: video.id, sourceDurationTicks: 3600)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: clip))
        let tape = try XCTUnwrap(EvidenceTape(duration: 6, samples: []))
        let quality = [100,500,1300,1700,2000].compactMap { tick in
            DirectorVisualSample(tick: Int64(tick), clippedLumaFraction: 0.02, lumaSpread: 0.5)
        }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], quality: quality))
        let draft = try DirectorRhythmPlanner.reviewedCinematicBaseline(evidence: evidence,
            ranges: [range(0,600),range(1200,600)], budget: .seconds15)
        let audio = MediaAsset(filename: "quiet.wav", kind: .audio, durationTicks: 3600)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 3600, track: 1)
        let audioScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let rhythm = try XCTUnwrap(DirectorSoundtrackEvidence(scope: audioScope, samples: []))
        let projection = try XCTUnwrap(rhythm.project(asset: audio, clip: bed, draftPlacementTicks: 0))
        let slots = DirectorRhythmPlanner.makeSlots(draft,evidence: evidence,soundtrack: projection)
        XCTAssertFalse(slots[0].variants.contains { $0.range.end == 480 })
        XCTAssertTrue(slots[0].variants.allSatisfy { variant in
            quality.filter { variant.range.contains($0.tick) }.count >= 2
        })
    }
}
