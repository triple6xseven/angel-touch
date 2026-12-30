// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

/// Review-only integration fixture. Copy into EditingCoreTests when
/// evaluating the adjacent shared-project patch. No app data is involved.
final class PartialReplacementTests: XCTestCase {
    private func observed() throws -> (MediaAsset, CaptionCue) {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 1800)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [
            .init(timestamp: 0, duration: 2, text: "one phrase", recognitionConfidence: 0.8)
        ]))
        let original = try XCTUnwrap(evidence.dynamicCues().first)
        var adopted = asset
        adopted.captionCues = [original]
        return (adopted, original)
    }

    func testSpanningRecognitionPreservesEvidenceAndUndoAfterReplacingMiddle() throws {
        let (asset, original) = try observed()
        let group = try XCTUnwrap(original.dynamic?.groups.first)
        let base = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 1800)])
        var actual = base
        let inserted = CaptionCue(startTicks: 300, durationTicks: 300, text: "manual correction")
        do {
            try actual.replaceCaptions(assetID: asset.id, sourceStartTicks: 300, sourceDurationTicks: 300, with: [inserted])
        } catch {
            XCTFail("BASELINE_PARTIAL_REPLACEMENT_REJECTED: \(error)")
            XCTAssertEqual(actual, base)
            return
        }
        let fragments = try XCTUnwrap(actual.assets[0].captionCues)
        XCTAssertEqual(fragments.count, 3)
        guard fragments.count == 3 else { return }
        XCTAssertEqual(fragments[0].id, original.id)
        XCTAssertNotEqual(fragments[2].id, original.id)
        XCTAssertEqual(fragments[1], inserted)
        XCTAssertEqual(fragments.map(\.startTicks), [0,300,600])
        XCTAssertEqual(fragments.map(\.durationTicks), [300,300,600])
        for fragment in [fragments[0], fragments[2]] {
            let kept = try XCTUnwrap(fragment.dynamic?.groups.first)
            XCTAssertEqual(kept.observation, group.observation)
            XCTAssertEqual(kept.id, group.id)
            XCTAssertEqual(kept.text, "one phrase")
            XCTAssertTrue(kept.clippedBySelection)
            XCTAssertFalse(kept.timingEdited)
        }
        try actual.validateDynamicCaptionObservations()
        let pages = try DynamicCaptionTimeline.prepare(project: actual)
        XCTAssertEqual(pages.pages.map(\.timeline), [0..<300,300..<600,600..<1200])
        var history = try ProjectHistory(base)
        try history.edit { $0 = actual }
        history.undo()
        XCTAssertEqual(history.current, base)
        history.redo()
        XCTAssertEqual(history.current, actual)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(actual)), actual)
    }

    func testEmptyPrefixAndSuffixDoNotRetainGhostGroups() throws {
        let first = DynamicCaptionGroup(text: "FIRST", startTicks: 100, endTicks: 200, origin: .manual)
        let second = DynamicCaptionGroup(text: "SECOND", startTicks: 500, endTicks: 700, origin: .manual)
        let original = CaptionCue(startTicks: 0, durationTicks: 1000, text: "FIRST SECOND",
                                  dynamic: .init(groups: [first, second], style: .init()))
        let asset = MediaAsset(filename: "gap.mov", kind: .video, durationTicks: 1200, captionCues: [original])
        let base = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 1200)])
        var tail = base
        // Prefix [0,50) lies wholly before the first actual group. Only the
        // surviving suffix must retain the original cue identity.
        try tail.replaceCaptions(assetID: asset.id, sourceStartTicks: 50, sourceDurationTicks: 250, with: [])
        let suffix = try XCTUnwrap(tail.assets[0].captionCues?.first)
        XCTAssertEqual(tail.assets[0].captionCues?.count, 1)
        XCTAssertEqual(suffix.id, original.id)
        XCTAssertEqual(suffix.dynamic?.groups.map(\.text), ["SECOND"])
        XCTAssertEqual(suffix.startTicks, 300)
        var head = base
        // Suffix [800,1000) contains no group. It must not be a ghost page.
        try head.replaceCaptions(assetID: asset.id, sourceStartTicks: 250, sourceDurationTicks: 550, with: [])
        let prefix = try XCTUnwrap(head.assets[0].captionCues?.first)
        XCTAssertEqual(head.assets[0].captionCues?.count, 1)
        XCTAssertEqual(prefix.id, original.id)
        XCTAssertEqual(prefix.dynamic?.groups.map(\.text), ["FIRST"])
        XCTAssertEqual(try CaptionTimeline.projected(project: head).map(\.text), ["FIRST"])
    }

    func testOutOfAssetObservationRefusesReplacementAtomically() throws {
        let asset = MediaAsset(filename: "short.mov", kind: .video, durationTicks: 600, captionCues: [])
        let base = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 600)])
        let observed = DynamicCaptionObservation(startTicks: 100, endTicks: 200, confidence: 0.8,
                        truncatedAtCaptureEnd: false, captureStartTicks: 0, captureEndTicks: 1200,
                        reportedTimestampSeconds: 1.0/6, reportedDurationSeconds: 1.0/6)
        let group = DynamicCaptionGroup(text: "invalid capture", startTicks: 100, endTicks: 200,
                                        origin: .recognitionSegment, observation: observed)
        XCTAssertTrue(group.isValid)
        let cue = CaptionCue(startTicks: 100, durationTicks: 100, text: group.text,
                            dynamic: .init(groups: [group], style: .init()))
        var actual = base
        XCTAssertThrowsError(try actual.replaceCaptions(assetID: asset.id, sourceStartTicks: 0,
                                                        sourceDurationTicks: 600, with: [cue])) {
            XCTAssertEqual($0 as? TimelineError, .invalidCaptionText)
        }
        XCTAssertEqual(actual, base)
    }
}
