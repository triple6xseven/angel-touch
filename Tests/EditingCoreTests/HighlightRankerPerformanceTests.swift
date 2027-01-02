// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

// Pinned baseline ranker. Kept only in this test to compare the exact
// ordered public output before the performance-only refactor.
private enum ReferenceHighlightRanker {
    private static let channels: [HighlightEvidence] = [.audio, .motion, .eventText]
    private static let noiseFloor = [0.035, 0.055, 0.08]
    private struct Bucket {
        var time: Double
        var values: [Double?]
    }
    private struct Baseline {
        var center: Double
        var spread: Double
    }

    /// Returns at most min(limit, 64) nonoverlapping cuts, best first. Ties
    /// prefer the earlier peak. Each cut includes up to three seconds of lead-in
    /// and two seconds of follow-through, clipped to [0, duration].
    /// Samples may be unordered. Invalid timestamps and invalid channels are ignored.
    /// A required cue is checked before overlap suppression and the output limit,
    /// so a competing cut without that cue cannot hide a valid candidate.
    /// `.eventText` must come from an already temporal novelty detector; in that
    /// explicit profile its strength is used directly, not baselined against
    /// other positive-only event annotations. Sound or motion must still
    /// independently corroborate it. Nil preserves the general ranker behavior.
    public static func suggestions(from samples: [HighlightSample], duration: Double,
                                   limit: Int = 5, requiredEvidence: HighlightEvidence? = nil,
                                   sensitive: Bool = false) -> [HighlightSuggestion] {
        guard duration.isFinite, duration > 0, limit > 0 else { return [] }
        let buckets = coalesce(samples, duration: duration)
        guard !buckets.isEmpty else { return [] }

        // Re-estimate a robust local baseline from up to 12 seconds of prior
        // signal, excluding this event. Quarter-second pooling bounds the work
        // per bucket even if the caller samples at the source frame rate.
        let global = (0..<3).map { c in baseline(buckets.compactMap { $0.values[c] }) }
        var previousStart = 0, previousEnd = 0
        var strengths: [[Double]] = []
        strengths.reserveCapacity(buckets.count)
        for (i, bucket) in buckets.enumerated() {
            while previousStart < i && bucket.time - buckets[previousStart].time > 12 { previousStart += 1 }
            previousEnd = max(previousEnd, previousStart)
            while previousEnd < i && bucket.time - buckets[previousEnd].time >= 1 { previousEnd += 1 }
            var row = [Double](repeating: 0, count: 3)
            for c in 0..<3 {
                guard let value = bucket.values[c] else { continue }
                if c == 2, requiredEvidence == .eventText {
                    // Temporal OCR novelty scores are discrete annotations,
                    // not raw confidence from every frame. For four or more
                    // sparse, equally strong annotations the old median is
                    // their positive score and would erase all of them. Only
                    // the explicit event profile consumes the detector's
                    // already-normalized signal directly.
                    row[c] = value
                    continue
                }
                let history = buckets[previousStart..<previousEnd].compactMap { $0.values[c] }
                let b = history.count >= 8 ? baseline(history) : global[c]
                if let b {
                    // A secondary, explicitly marked review pass may admit
                    // smaller dual-channel changes in compressed footage.
                    // Event-text profiles retain the original thresholds.
                    let floor = sensitive && requiredEvidence == nil
                        ? [0.020, 0.035, 0.08][c] : noiseFloor[c]
                    let scale = max(floor, b.spread)
                    row[c] = min(1, max(0, (value - b.center - scale) / (4 * scale)))
                } else if c == 2 {
                    // A sparse event annotation carries direct evidence even
                    // without an estimated baseline. Never admit text by itself.
                    row[c] = value
                }
            }
            strengths.append(row)
        }

        var candidates: [HighlightSuggestion] = []
        var left = 0, right = 0
        for (i, bucket) in buckets.enumerated() {
            guard strengths[i].contains(where: { $0 >= 0.45 }) else { continue }
            while left < i && bucket.time - buckets[left].time > 0.65 { left += 1 }
            right = max(right, i + 1)
            while right < buckets.count && buckets[right].time - bucket.time <= 0.65 { right += 1 }
            var aligned = strengths[i]
            for j in left..<right where j != i {
                let weight = 1 - 0.5 * abs(buckets[j].time - bucket.time) / 0.65
                for c in 0..<3 { aligned[c] = max(aligned[c], weight * strengths[j][c]) }
            }
            let cues = (0..<3).filter { aligned[$0] >= 0.45 }.map { channels[$0] }
            guard cues.count >= 2 else { continue }
            if let requiredEvidence, !cues.contains(requiredEvidence) { continue }
            let ordered = aligned.sorted(by: >)
            let score = 0.5 * ordered[0] + 0.4 * ordered[1] + 0.1 * ordered[2]
            let start = max(0, bucket.time - 3), end = min(duration, bucket.time + 2)
            guard end > start else { continue }
            candidates.append(.init(start: start, end: end, peakTime: bucket.time,
                                    score: score, evidence: cues))
        }
        candidates.sort { a, b in a.score == b.score ? a.peakTime < b.peakTime : a.score > b.score }
        var accepted: [HighlightSuggestion] = []
        for candidate in candidates {
            guard !accepted.contains(where: { $0.start < candidate.end && candidate.start < $0.end }) else { continue }
            accepted.append(candidate)
            if accepted.count == min(64, limit) { break }
        }
        return accepted
    }

    private static func coalesce(_ samples: [HighlightSample], duration: Double) -> [Bucket] {
        let valid = samples.filter { $0.time.isFinite && $0.time >= 0 && $0.time < duration }
            .sorted { $0.time < $1.time }
        var result: [Bucket] = []
        for sample in valid {
            let values = [sample.audioRMS, sample.sceneActivity, sample.textEvidence].map { v -> Double? in
                guard let v, v.isFinite, (0...1).contains(v) else { return nil }
                return v
            }
            guard values.contains(where: { $0 != nil }) else { continue }
            if let last = result.indices.last, sample.time - result[last].time < 0.25 {
                for c in 0..<3 {
                    if let v = values[c] { result[last].values[c] = max(result[last].values[c] ?? v, v) }
                }
            } else {
                result.append(.init(time: sample.time, values: values))
            }
        }
        return result
    }

    private static func baseline(_ xs: [Double]) -> Baseline? {
        guard xs.count >= 4 else { return nil }
        let ordered = xs.sorted()
        let center = median(ordered)
        let deviations = ordered.map { abs($0 - center) }.sorted()
        return .init(center: center, spread: 1.4826 * median(deviations))
    }
    private static func median(_ xs: [Double]) -> Double {
        let m = xs.count / 2
        return xs.count.isMultiple(of: 2) ? (xs[m - 1] + xs[m]) * 0.5 : xs[m]
    }
}

final class HighlightRankerPerformanceTests: XCTestCase {
    func testBoundedRankerMatchesPreviousOutputs() {
        var seed: UInt64 = 14
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1
            return Double(seed >> 40) / Double(1 << 24)
        }
        let profiles: [(HighlightEvidence?, Bool)] = [(nil,false),(nil,true),(.eventText,false),(.audio,false),(.motion,false)]
        for scenario in 0..<72 {
            let rows = (0..<180).map { i -> HighlightSample in
                let t = Double(i)*0.25
                let a = rand(), m = rand(), e = rand()
                let quiet = (scenario + i) % 17 != 0
                return .init(time: t, audioRMS: a < 0.1 ? nil : (quiet ? 0.25 : a),
                    sceneActivity: m < 0.1 ? nil : (quiet ? 0.35 : m),
                    textEvidence: e < 0.85 ? nil : e)
            }
            let input = scenario.isMultiple(of:2) ? rows : Array(rows.reversed())
            for (required, sensitive) in profiles {
                XCTAssertEqual(HighlightRanker.suggestions(from:input,duration:45,limit:16,requiredEvidence:required,sensitive:sensitive),
                    ReferenceHighlightRanker.suggestions(from:input,duration:45,limit:16,requiredEvidence:required,sensitive:sensitive))
            }
        }
        let near = [Double(0.25), 0.25 + 0.035, 0.4, 0.43]
        var edges: [HighlightSample] = []
        for i in 0..<80 {
            let time = Double(i) * 0.25
            let motion: Double = i % 7 == 0 ? 1 : 0.3
            let text: Double? = (i == 16 || i == 41) ? 1 : nil
            edges.append(.init(time: time, audioRMS: near[i % 4], sceneActivity: motion, textEvidence: text))
        }
        for (required,sensitive) in profiles {
            XCTAssertEqual(HighlightRanker.suggestions(from:edges,duration:20,requiredEvidence:required,sensitive:sensitive),
                           ReferenceHighlightRanker.suggestions(from:edges,duration:20,requiredEvidence:required,sensitive:sensitive))
        }
    }

    func testMotionReusePreservesAbsentRowsAndRejectsOtherChannels() throws {
        let motion = [HighlightSample(time: 0), .init(time:0.25,sceneActivity:0),
                      .init(time:0.5,sceneActivity:0.8), .init(time:0.75)]
        let tape=try XCTUnwrap(EvidenceTape(duration:1,samples:motion))
        XCTAssertEqual(tape.reusableMotionRows(exactDuration:1),motion)
        XCTAssertNil(tape.reusableMotionRows(exactDuration:1.0.nextUp))
        for rows in [[HighlightSample(time:0)], [], motion + [.init(time:0.5,audioRMS:0)],
                     motion + [.init(time:0.5,textEvidence:0)]] {
            let other=try XCTUnwrap(EvidenceTape(duration:1,samples:rows))
            XCTAssertNil(other.reusableMotionRows(exactDuration:1))
        }
    }
}
