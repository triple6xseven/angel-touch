// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorRhythmReviewTests: XCTestCase {
    private func fixture(soundDuration: Int64 = 8700) throws -> (Project, Clip, MediaAsset, Clip, MediaAsset, DirectorRhythmProposal) {
        let video = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12000)
        let input = Clip(assetID: video.id, sourceDurationTicks: 12000)
        let scope = try XCTUnwrap(DirectorScope(asset: video, clip: input))
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: []))
        let quality = (0..<40).compactMap { DirectorVisualSample(tick: Int64($0) * 300 + 150, clippedLumaFraction: 0.02, lumaSpread: 0.5) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: nil, quality: quality))
        let ranges = [DirectorRange(start: 0, end: 2400)!, DirectorRange(start: 3600, end: 6000)!, DirectorRange(start: 7200, end: 11100)!]
        let shots = ranges.enumerated().map { i,r in
            DirectorShot(range: r, representativeTick: r.start + r.duration/2, score: 0.7,
                         reasons: i == 0 ? [.visualQuality] : [.userPinned])
        }
        let baseline = DirectorDraft(scope: scope, mode: .cinematicMusic, budget: .seconds15,
            selection: .init(pinned: Set(ranges.dropFirst())), alternatives: shots, shots: shots, evidenceSnapshot: evidence)
        let audio = MediaAsset(filename: "pulse.wav", kind: .audio, durationTicks: soundDuration)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: soundDuration, track: 1)
        let soundScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let markers = [Int64(2400),2700,4800].map { DirectorProjectedBeat(source: .init(sourceTick: $0, strength: 0.8), draftTick: $0, projectTick: 12000+$0) }
        let projected = DirectorSoundtrackProjection(sourceScope: soundScope, proposedClip: bed, appendOriginTicks: 12000,
            draftStartTicks: 0, draftEndTicks: soundDuration, estimatedSourceBPM: nil, status: .observedTempoUncertain, beats: markers)
        let result = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: evidence, soundtrack: projected)
        let project = Project(assets: [video,audio], clips: [input,bed], canvasWidth: 320, canvasHeight: 180)
        return (project,input,video,bed,audio,result)
    }

    func testRhythmReviewPreservesMatteAndRejectsChangedCompanion() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture()
        let matte = MediaAsset(filename: "owned-matte.mov", kind: .subjectMatte, durationTicks: video.sourceDurationTicks)
        var masked = video
        masked.subjectMatte = try XCTUnwrap(SubjectMatte(assetID: matte.id, sourceStartTicks: masked.sourceStartTicks,
                                                        sourceDurationTicks: masked.sourceDurationTicks))
        var complete = base
        complete.assets.append(matte); complete.clips[0] = masked
        try complete.validate()
        XCTAssertThrowsError(try proposal.reviewedMontage(videoAsset: asset, originalVideo: masked,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)) {
            XCTAssertEqual($0 as? DirectorRhythmMontageIssue, .missingSubjectMatte)
        }
        let review = try DirectorRhythmReview(revision: UUID(), base: complete, proposal: proposal,
            choice: .prioritizeDuration, video: masked, videoAsset: asset, soundtrack: bed, soundtrackAsset: audio)
        let montage = try XCTUnwrap(review.montage)
        XCTAssertEqual(montage.project.assets, [asset,audio,matte])
        XCTAssertTrue(montage.project.clips.filter { $0.assetID == asset.id }.allSatisfy { $0.subjectMatte == masked.subjectMatte })
        let output = try review.applying(to: complete, revision: review.revision)
        XCTAssertEqual(output.assets, complete.assets)
        XCTAssertEqual(Array(output.clips.prefix(complete.clips.count)), complete.clips)
        var changed = complete
        changed.assets[2].filename = "replaced-matte.mov"
        try changed.validate()
        XCTAssertThrowsError(try montage.appending(to: changed))
    }

    func testReviewKeepsExactIDsAndRejectsChangedRevisionOrProject() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture()
        let revision = UUID()
        let review = try DirectorRhythmReview(revision: revision, base: base, proposal: proposal,
            choice: .prioritizeDuration, video: video, videoAsset: asset, soundtrack: bed, soundtrackAsset: audio)
        let candidate = try review.applying(to: base, revision: revision)
        XCTAssertEqual(candidate, try review.applying(to: base, revision: revision))
        XCTAssertEqual(Array(candidate.clips.dropFirst(base.clips.count)).map(\.id), review.montage?.project.clips.map(\.id))
        XCTAssertEqual(Array(candidate.clips.prefix(base.clips.count)), base.clips)
        XCTAssertThrowsError(try review.applying(to: base, revision: UUID()))
        var changed = base
        changed.clips[1].timelineStartTicks = 1
        XCTAssertThrowsError(try review.applying(to: changed, revision: revision))
        let refined = try XCTUnwrap(review.proposal.shots.first)
        XCTAssertNotEqual(refined.range, refined.original.range)
        XCTAssertEqual(review.originalRange(forDisplayedRange: refined.range), refined.original.range)
        XCTAssertNil(review.originalRange(forDisplayedRange: DirectorRange(start: 1,end: 2)!))
    }

    func testShorterExplicitChoiceRefusesOverhangAndRasterCountsOnlyObservedEvents() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture(soundDuration: 8900)
        XCTAssertEqual(proposal.status, .durationTradeoff)
        let review = try DirectorRhythmReview(revision: UUID(), base: base, proposal: proposal,
            choice: .shorterAligned, video: video, videoAsset: asset, soundtrack: bed, soundtrackAsset: audio)
        XCTAssertEqual(review.admissionIssue, .soundtrackOverhang)
        XCTAssertNil(review.montage)
        XCTAssertThrowsError(try review.applying(to: base, revision: review.revision))
        let columns = review.columns(maximum: 10_000)
        XCTAssertEqual(columns.count, 320)
        XCTAssertEqual(columns.reduce(0) { $0+$1.observedBeats }, 3)
        XCTAssertEqual(columns.reduce(0) { $0+$1.matchedCuts }, 2)
        XCTAssertEqual(columns.reduce(0) { $0+$1.unmatchedCuts }, 0)
        XCTAssertTrue(review.columns(maximum: 0).isEmpty)
    }
    func testDisplayOnlyOverhangCannotPresentStaleSoundtrackMetadata() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture(soundDuration: 8900)
        var changedBed = bed
        changedBed.audioEnvelope = ClipAudioEnvelope(sourceStartTicks: 0,
            sourceDurationTicks: bed.sourceDurationTicks, gainPercent: 0, fadeInTicks: 0, fadeOutTicks: 0)
        var changedBase = base
        changedBase.clips[1] = changedBed
        try changedBase.validate()
        XCTAssertThrowsError(try DirectorRhythmReview(revision: UUID(), base: changedBase, proposal: proposal,
            choice: .shorterAligned, video: video, videoAsset: asset, soundtrack: changedBed, soundtrackAsset: audio)) {
            XCTAssertEqual($0 as? DirectorRhythmMontageIssue, .staleSource)
        }
    }

    func testSingleRasterColumnPreservesBothCutKindsAndOnlyMeasuredMarks() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture()
        let review = try DirectorRhythmReview(revision: UUID(), base: base, proposal: proposal,
            choice: .prioritizeDuration, video: video, videoAsset: asset, soundtrack: bed, soundtrackAsset: audio)
        let column = try XCTUnwrap(review.columns(maximum: 1).first)
        XCTAssertEqual(column.observedBeats, 3)
        XCTAssertEqual(column.matchedCuts, 1)
        XCTAssertEqual(column.unmatchedCuts, 1)
    }

    func testNewCaptionCrossingOldRefinedBoundaryRefusesReview() throws {
        let (base,video,asset,bed,audio,proposal) = try fixture()
        let boundary = try XCTUnwrap(proposal.shots.first?.range.end)
        var newAsset = asset
        newAsset.captionCues = [CaptionCue(startTicks: boundary-1, durationTicks: 2, text: "new speech")]
        var changed = base
        changed.assets[0] = newAsset
        try changed.validate()
        XCTAssertThrowsError(try DirectorRhythmReview(revision: UUID(), base: changed, proposal: proposal,
            choice: .prioritizeDuration, video: video, videoAsset: newAsset, soundtrack: bed, soundtrackAsset: audio)) {
            XCTAssertEqual($0 as? DirectorRhythmMontageIssue, .staleSource)
        }
        XCTAssertThrowsError(try proposal.reviewedMontage(videoAsset: newAsset, originalVideo: video,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)) {
            XCTAssertEqual($0 as? DirectorRhythmMontageIssue, .staleSource)
        }
        let baselineBoundary = try XCTUnwrap(proposal.baseline.shots.first?.range.end)
        newAsset.captionCues = [.init(startTicks: baselineBoundary - 1, durationTicks: 2, text: "new speech")]
        XCTAssertThrowsError(try proposal.baseline.montageProject(asset: newAsset, original: video,
            canvasWidth: 320, canvasHeight: 180)) { XCTAssertEqual($0 as? DirectorError, .staleSource) }
        newAsset.captionCues = [.init(startTicks: baselineBoundary - 1, durationTicks: 1, text: "touching")]
        XCTAssertNoThrow(try proposal.baseline.montageProject(asset: newAsset, original: video,
            canvasWidth: 320, canvasHeight: 180))
    }

    func testReviewRefusesAppendEndOverflowBeforeOfferingApply() throws {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12000)
        let video = Clip(assetID: asset.id, sourceDurationTicks: 12000,
                         timelineStartTicks: Int64.max-16000)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: video))
        let tape = try XCTUnwrap(EvidenceTape(duration: 20, samples: []))
        let quality = (0..<40).compactMap { DirectorVisualSample(tick: Int64($0)*300+150,
            clippedLumaFraction: 0.02, lumaSpread: 0.5) }
        let evidence = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: nil, quality: quality))
        let ranges = [DirectorRange(start: 0, end: 3000)!, DirectorRange(start: 3600, end: 6600)!]
        let baseline = try DirectorRhythmPlanner.reviewedCinematicBaseline(evidence: evidence,
            ranges: ranges, budget: .seconds15)
        let audio = MediaAsset(filename: "audio.wav", kind: .audio, durationTicks: 1000)
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 1000, track: 1)
        let soundScope = try XCTUnwrap(DirectorSoundtrackScope(asset: audio, clip: bed))
        let sound = try XCTUnwrap(DirectorSoundtrackEvidence(scope: soundScope, samples: []))
        let project = Project(assets: [asset,audio], clips: [video,bed], canvasWidth: 320, canvasHeight: 180)
        try project.validate()
        let projected = try XCTUnwrap(sound.project(asset: audio, clip: bed, draftPlacementTicks: 0,
            appendOriginTicks: Int64.max-4000))
        let proposal = try DirectorRhythmPlanner.refine(baseline: baseline, evidence: evidence, soundtrack: projected)
        XCTAssertEqual(proposal.durationTicks, 6000)
        XCTAssertThrowsError(try proposal.reviewedMontage(videoAsset: asset, originalVideo: video,
            soundtrackAsset: audio, originalSoundtrack: bed, canvasWidth: 320, canvasHeight: 180)) {
            XCTAssertEqual($0 as? DirectorRhythmMontageIssue, .invalidTiming)
        }
        let review = try DirectorRhythmReview(revision: UUID(), base: project, proposal: proposal,
            choice: .prioritizeDuration, video: video, videoAsset: asset, soundtrack: bed, soundtrackAsset: audio)
        XCTAssertEqual(review.admissionIssue, .invalidTiming)
        XCTAssertNil(review.montage)
        XCTAssertThrowsError(try review.applying(to: project, revision: review.revision))
    }

}
