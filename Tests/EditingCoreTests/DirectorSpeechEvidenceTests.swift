// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DirectorSpeechEvidenceTests: XCTestCase {
    private func fixture(start: Int64 = 4801, duration: Int64 = 12_000) throws -> DirectorScope {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: start + duration)
        return try XCTUnwrap(DirectorScope(asset: asset, clip: Clip(assetID: asset.id, sourceStartTicks: start, sourceDurationTicks: duration)))
    }
    private func sample(_ start: Double, _ duration: Double, _ text: String = "one two", confidence: Double? = 0.8) -> DirectorSpeechSample {
        .init(timestamp: start, duration: duration, text: text, recognitionConfidence: confidence)
    }
    func testRawGroupIsNotSplitAtArtificialDisplayPageBoundary() throws {
        let scope = try fixture()
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [sample(0.1, 4)]))
        XCTAssertEqual(evidence.segments.map(\.range), [DirectorRange(start: 4861, end: 7261)!])
        XCTAssertEqual(evidence.segments[0].recognitionConfidence, 0.8)
        let cues = evidence.suggestedCaptions(existing: nil)
        XCTAssertEqual(cues.map(\.startTicks), [4861, 6661])
        XCTAssertTrue(evidence.segments[0].range.contains(6661))
        XCTAssertEqual(evidence.unknown, [DirectorRange(start: 4801, end: 4861)!, DirectorRange(start: 7261, end: 16801)!])
    }
    func testUserEditedOrDeletedCaptionsRemainAuthoritative() throws {
        let scope = try fixture()
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [sample(1, 2)]))
        let edited = [CaptionCue(startTicks: 5500, durationTicks: 900, text: "manual wording")]
        XCTAssertEqual(evidence.suggestedCaptions(existing: edited), edited)
        XCTAssertEqual(evidence.suggestedCaptions(existing: []), [])
        XCTAssertFalse(evidence.suggestedCaptions(existing: nil).isEmpty)
    }
    func testAbsoluteOffsetOverlapsAndMissingRanges() throws {
        let scope = try fixture()
        let capture = DirectorRange(start: 6001, end: 7801)!
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: capture, samples: [sample(1, 3), sample(0.25, 1, confidence: nil)]))
        XCTAssertEqual(evidence.segments.map(\.range), [DirectorRange(start: 6151, end: 6751)!, DirectorRange(start: 6601, end: 7801)!])
        XCTAssertFalse(evidence.segments[0].truncatedAtCaptureEnd)
        XCTAssertTrue(evidence.segments[1].truncatedAtCaptureEnd)
        XCTAssertEqual(evidence.unknown, [DirectorRange(start: 4801, end: 6151)!, DirectorRange(start: 7801, end: 16801)!])
        let none = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: capture, samples: []))
        XCTAssertEqual(none.unknown, [scope.range])
    }
    func testDisplayGroupingDoesNotRoundAlreadyProjectedSourceTicksAgain() throws {
        let scope = try fixture()
        let original = sample(0, 0.035, "fractional")
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [original]))
        let direct = CaptionTimeline.cues(words: [.init(timestamp: original.timestamp, duration: original.duration, text: original.text)],
            sourceStartTicks: scope.range.start, sourceDurationTicks: scope.range.duration)
        let generated = evidence.suggestedCaptions(existing: nil)
        XCTAssertEqual(generated.map(\.startTicks), direct.map(\.startTicks))
        XCTAssertEqual(generated.map(\.durationTicks), direct.map(\.durationTicks))
    }
    func testDirectorProtectsActualGroupAndDoesNotInventCaptionReasonOrReplaceEdits() throws {
        let scope = try fixture()
        let raw = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [sample(0.1, 4)]))
        let tape = try XCTUnwrap(EvidenceTape(duration: Double(scope.range.duration) / 600, samples: []))
        let observed = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: nil, rawSpeech: raw))
        XCTAssertEqual(observed.speechOrigin, .finalLocalSegments)
        XCTAssertEqual(observed.speech, [DirectorRange(start: 4861, end: 7261)!])
        XCTAssertEqual(observed.rawSpeech, raw)
        let draft = try EditingDirector.plan(evidence: observed, mode: .talkingVideo, budget: .seconds15)
        XCTAssertFalse(draft.shots.isEmpty)
        XCTAssertTrue(draft.shots.contains { $0.range.contains(observed.speech[0]) })
        XCTAssertTrue(draft.shots.allSatisfy { $0.reasons.contains(.observedSpeechSegment) && !$0.reasons.contains(.captionedSpeech) })
        XCTAssertTrue(draft.shots.allSatisfy { !($0.range.start > 4861 && $0.range.start < 7261) && !($0.range.end > 4861 && $0.range.end < 7261) })
        let manual = CaptionCue(startTicks: 5500, durationTicks: 700, text: "edited")
        let edited = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [manual], rawSpeech: raw))
        XCTAssertEqual(edited.speechOrigin, .storedCaptions)
        XCTAssertNil(edited.rawSpeech)
        XCTAssertEqual(edited.speech, [DirectorRange(start: 5500, end: 6200)!])
        let deleted = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], rawSpeech: raw))
        XCTAssertEqual(deleted.speechOrigin, .storedCaptions)
        XCTAssertNil(deleted.rawSpeech)
        XCTAssertTrue(deleted.speech.isEmpty)
        XCTAssertTrue(try EditingDirector.plan(evidence: deleted, mode: .talkingVideo, budget: .seconds15).shots.isEmpty)
        let different = try fixture()
        let stale = try XCTUnwrap(DirectorSpeechEvidence(scope: different, capture: different.range, samples: [sample(0.1, 4)]))
        XCTAssertNil(DirectorEvidence(scope: scope, tape: tape, captions: nil, rawSpeech: stale))
    }
    func testExplicitCaptionDraftUsesStableIDsAndRejectsLateUserEdits() throws {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12000)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 4801, sourceDurationTicks: 6000)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [sample(0.1, 4)]))
        var draft = try XCTUnwrap(DirectorSpeechCaptionDraft(evidence: evidence, asset: asset, clip: clip))
        let keys = draft.cues.map(\.id)
        let bounds = draft.cues.map { [$0.startTicks, $0.durationTicks] }
        try draft.replaceText(cueID: keys[0], with: "My words")
        XCTAssertEqual(draft.cues.map(\.id), keys)
        XCTAssertEqual(draft.cues.map { [$0.startTicks, $0.durationTicks] }, bounds)
        let edited = draft
        XCTAssertThrowsError(try draft.replaceText(cueID: keys[0], with: " "))
        XCTAssertEqual(draft, edited)
        let project = Project(assets: [asset], clips: [clip], canvasWidth: 640, canvasHeight: 360)
        let applied = try draft.applying(to: project)
        XCTAssertEqual(applied.assets[0].captionCues, draft.cues)
        XCTAssertEqual(applied.clips, project.clips)
        XCTAssertNil(project.assets[0].captionCues)
        var deleted = project
        try deleted.replaceCaptions(assetID: asset.id, sourceStartTicks: scope.range.start,
                                    sourceDurationTicks: scope.range.duration, with: [])
        XCTAssertThrowsError(try draft.applying(to: deleted))
        XCTAssertThrowsError(try draft.applying(to: applied))
        XCTAssertNil(DirectorSpeechCaptionDraft(evidence: evidence, asset: applied.assets[0], clip: clip))
    }
    func testCommittedGeneratedPagesKeepTrustedRawPhraseProtection() throws {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 12000)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 4801, sourceDurationTicks: 6000)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        let raw = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [sample(0.1, 4)]))
        let review = try XCTUnwrap(DirectorSpeechCaptionDraft(evidence: raw, asset: asset, clip: clip))
        let before = Project(assets: [asset], clips: [clip], canvasWidth: 640, canvasHeight: 360)
        let after = try review.applying(to: before)
        let tape = try XCTUnwrap(EvidenceTape(duration: 10, samples: []))
        let binding = try XCTUnwrap(review.confirmedBinding(in: after))
        let committed = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: after.assets[0].captionCues, rawSpeech: raw, confirmedSpeechBinding: binding))
        XCTAssertEqual(committed.speech, raw.segments.map(\.range))
        XCTAssertTrue(committed.speech.contains { $0.start < 6661 && 6661 < $0.end })
        XCTAssertEqual(committed.speechOrigin, .storedCaptions)
        XCTAssertNotNil(committed.confirmedSpeechBinding)
        let untrusted = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: after.assets[0].captionCues, rawSpeech: raw))
        XCTAssertEqual(untrusted.speech.count, 2)
        XCTAssertNil(untrusted.rawSpeech)
        var changed = try XCTUnwrap(after.assets[0].captionCues)
        changed[0].text = "User revised after Apply"
        let modified = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: changed, confirmedSpeechBinding: binding))
        XCTAssertNil(modified.confirmedSpeechBinding)
        XCTAssertNil(modified.rawSpeech)
        let deleted = try XCTUnwrap(DirectorEvidence(scope: scope, tape: tape, captions: [], confirmedSpeechBinding: binding))
        XCTAssertTrue(deleted.speech.isEmpty)
        XCTAssertNil(deleted.rawSpeech)
    }
    func testExactCaptureEndpointNotFalselyTruncatedAndControlsAreNotSpeech() throws {
        let scope = try fixture()
        let capture = DirectorRange(start: 6001, end: 6181)!
        let exact = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: capture, samples: [sample(0.1, 0.2)]))
        XCTAssertEqual(exact.segments[0].range.end, capture.end)
        XCTAssertFalse(exact.segments[0].truncatedAtCaptureEnd)
        XCTAssertNil(DirectorSpeechEvidence(scope: scope, capture: capture, samples: [sample(0, 0.1, "\u{1}\u{7f}")]))
        XCTAssertNil(DirectorSpeechEvidence(scope: scope, capture: capture, samples: [sample(0, 0.1, "\u{0}")]))
    }
    func testMalformedAndUnboundedRecognizerEvidenceRefused() throws {
        let scope = try fixture()
        for invalid in [sample(.nan, 1), sample(-1, 1), sample(0, .infinity), sample(0, 0), sample(20, 1), sample(0, 1, "  "), sample(0, 1, confidence: -.infinity), sample(0, 1, confidence: 1.01)] {
            XCTAssertNil(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [invalid]))
        }
        XCTAssertNil(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: Array(repeating: sample(0, 1), count: 4097)))
        XCTAssertNil(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: Array(repeating: sample(0, 1, String(repeating: "a", count: 1024)), count: 129)))
        let large = try fixture(duration: 36_001)
        XCTAssertNil(DirectorSpeechEvidence(scope: large, capture: large.range, samples: []))
    }
}
