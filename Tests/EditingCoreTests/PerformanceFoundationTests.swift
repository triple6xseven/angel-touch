// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class PerformanceFoundationTests: XCTestCase {
    private func chain(_ count: Int) -> (MediaAsset, [Clip]) {
        let asset = MediaAsset(filename: "test.mov", kind: .video, durationTicks: 600)
        let clips = (0..<count).map {
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: Int64($0) * 600)
        }
        return (asset, clips)
    }

    private func transition(_ a: Clip, _ b: Clip, _ duration: Int64,
                            style: ClipTransition.Style = .black) -> ClipTransition {
        ClipTransition(fromClipID: a.id, toClipID: b.id, durationTicks: duration, style: style)
    }

    func testPruneResolvesEachAcceptedWindowOnlyOnce() {
        let (asset, clips) = chain(129)
        let cuts = zip(clips, clips.dropFirst()).map { transition($0.0, $0.1, 80) }
        let p = Project(assets: [asset], clips: Array(clips.reversed()), transitions: cuts)
        var calls = 0
        let actual = prunedTransitions(cuts) { t in
            calls += 1
            return p.dipWindow(t)
        }
        XCTAssertEqual(actual, cuts)
        XCTAssertEqual(calls, 128)
    }

    func testGreedyOrderAndRejectedDestinationRemainEligible() throws {
        let (asset, clips) = chain(3)
        let first = transition(clips[0], clips[1], 1000)
        let rejected = transition(clips[1], clips[2], 360)
        let retry = transition(clips[1], clips[2], 80, style: .white)
        var p = Project(assets: [asset], clips: clips, transitions: [first, rejected, retry])
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, [first, retry])
        let near = transition(clips[0], clips[1], 600)
        let far = transition(clips[1], clips[2], 600, style: .zoom)
        p.transitions = [far, near]
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, [far, near]) // touching windows, original order
        XCTAssertEqual(try p.transitionWindows().map(\.cut), [600, 1200])
    }

    func testFirstMatchOnMalformedDuplicateIDsAndOverflow() {
        let (asset, clips) = chain(3)
        var wrong = clips[0]; wrong.track = 1
        let a = transition(clips[0], clips[1], 80)
        let b = transition(clips[1], clips[2], 80)
        var p = Project(assets: [asset], clips: [wrong] + clips, transitions: [a, b])
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, [b])
        p.clips = clips + [wrong]; p.transitions = [a, b]
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, [a, b])
        var audio = asset; audio.kind = .audio
        p.assets = [audio, asset]; p.transitions = [a, b]
        p.pruneTransitions()
        XCTAssertTrue(p.transitions.isEmpty)
        p.assets = [asset, audio]; p.transitions = [a, b]
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, [a, b])

        var left = clips[0], right = clips[1]
        left.timelineStartTicks = Int64.max - 599
        right.timelineStartTicks = Int64.min
        p.clips = [left, right, clips[2]]; p.transitions = [a, b]
        p.pruneTransitions()
        XCTAssertTrue(p.transitions.isEmpty)
        left.timelineStartTicks = Int64.max - 600
        right.timelineStartTicks = Int64.max
        p.clips = [left, right, clips[2]]; p.transitions = [a, b]
        p.pruneTransitions()
        XCTAssertTrue(p.transitions.isEmpty)
    }

    func testPruneDoesNotImposeValidationCountLimit() {
        let (asset, clips) = chain(130)
        let cuts = zip(clips, clips.dropFirst()).map { transition($0.0, $0.1, 80) }
        var p = Project(assets: [asset], clips: clips, transitions: cuts)
        XCTAssertThrowsError(try p.transitionWindows())
        p.pruneTransitions()
        XCTAssertEqual(p.transitions, cuts)
    }

    func testVariableVelocityGuideFractionsAtLargeOrigin() throws {
        let pieces = try (0..<256).map {
            try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: $0.isMultiple(of: 2) ? 300 : 1200))
        }
        let plan = try XCTUnwrap(VelocityPlan(pieces: pieces))
        let origin = Int64.max - plan.timelineDuration
        var clip = Clip(assetID: UUID(), sourceDurationTicks: plan.sourceDuration, timelineStartTicks: origin)
        clip.velocityPlan = plan
        let markers = (0..<1024).map { BeatMarker(time: Double($0) * 0.25, strength: 0.8) }
        let guide = try XCTUnwrap(BeatGuide(analysis: .init(markers: markers, estimatedBPM: nil), sourceClip: clip))
        let reference = try XCTUnwrap(clip.timeMap)
        XCTAssertEqual(guide.timelineTicks.count, 1024)
        for marker in guide.timelineTicks {
            XCTAssertEqual(guide.fraction(of: marker),
                           Double(marker - reference.timelineStart) / Double(reference.timelineEnd - reference.timelineStart))
        }
        XCTAssertEqual(guide.fraction(of: origin), 0)
        XCTAssertNil(guide.fraction(of: Int64.max))
        XCTAssertNil(guide.fraction(of: Int64.min))
    }

    func testAbsoluteBeatThresholdPreservesInclusiveBoundary() {
        let starts = Array(stride(from: 25, through: 250, by: 25))
        let before = Set(starts.map { $0 - 1 })
        let pulse = Set(starts)
        func samples(_ level: Double) -> [HighlightSample] {
            (0..<300).map { i in
                HighlightSample(time: (Double(i) + 0.5) * 0.02,
                                audioRMS: pulse.contains(i) ? level : (before.contains(i) ? 0.013 : 0))
            }
        }
        let found = BeatAnalyzer.analyze(samples: samples(0.025), duration: 6)
        XCTAssertEqual(found.markers.map(\.time), starts.map { (Double($0) + 0.5) * 0.02 })
        XCTAssertEqual(found.estimatedBPM ?? 0, 120, accuracy: 0.5)
        XCTAssertTrue(BeatAnalyzer.analyze(samples: samples(0.025.nextDown), duration: 6).markers.isEmpty)
    }
}
