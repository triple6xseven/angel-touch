// SPDX-License-Identifier: MIT
import Foundation

/// An observation from recorded, local video; no audio or image data is retained here.
/// Time is in seconds from the start of the source. Known channels must be in 0...1.
/// audioRMS is linear full-scale RMS, sceneActivity is frame-to-frame change, and
/// textEvidence is caller-supplied evidence of a NEW relevant on-screen event
/// (not the general confidence of recognizing static HUD text). nil means unavailable.
public struct HighlightSample: Equatable, Sendable {
    public let time: Double
    public let audioRMS: Double?
    public let sceneActivity: Double?
    public let textEvidence: Double?

    public init(time: Double, audioRMS: Double? = nil, sceneActivity: Double? = nil,
                textEvidence: Double? = nil) {
        self.time = time
        self.audioRMS = audioRMS
        self.sceneActivity = sceneActivity
        self.textEvidence = textEvidence
    }
}

public enum HighlightEvidence: String, Codable, Equatable, Sendable {
    case audio, motion, eventText
}

/// A proposed non-destructive cut of the source, with an exclusive end time.
/// score is a relative ranking in 0...1, not a probability.
public struct HighlightSuggestion: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let peakTime: Double
    public let score: Double
    public let evidence: [HighlightEvidence]
}

/// Deterministic heuristic for reviewing gameplay recordings, not a game-specific
/// kill classifier. Multiple cues reduce single-signal false positives; menus with
/// simultaneous motion and audio may still rank highly. Suggestions require review.
public enum HighlightRanker {
    private static let channels: [HighlightEvidence] = [.audio, .motion, .eventText]
    private static let noiseFloor = [0.035, 0.055, 0.08]
    private struct Bucket {
        var time: Double
        var values: [Double?]
        // Each retained channel maximum belongs to its measured timestamp,
        // not to the unrelated first observation that opened the bucket.
        var times: [Double]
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
        rank(from: samples, duration: duration, limit: limit,
             requiredEvidence: requiredEvidence, sensitive: sensitive, protecting: [])
    }

    /// Keep strict candidates first; when there is room, supplement them with
    /// the already-defined sensitive dual-cue profile, never evicting strict
    /// cuts. The caller must disclose the sensitive review policy.
    public static func reviewSuggestions(from samples: [HighlightSample], duration: Double,
                                         limit: Int = 16) -> (suggestions: [HighlightSuggestion], usedSensitive: Bool) {
        let strict = suggestions(from: samples, duration: duration, limit: limit)
        let remaining = min(64, limit) - strict.count
        guard remaining > 0 else { return (strict, false) }
        let extra = rank(from: samples, duration: duration, limit: remaining,
                         requiredEvidence: nil, sensitive: true, protecting: strict)
        return (strict + extra, !extra.isEmpty)
    }

    private static func rank(from samples: [HighlightSample], duration: Double, limit: Int,
                             requiredEvidence: HighlightEvidence?, sensitive: Bool,
                             protecting protected: [HighlightSuggestion]) -> [HighlightSuggestion] {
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
                // A secondary, explicitly marked review pass may admit
                // smaller dual-channel changes in compressed footage.
                // Event-text profiles retain the original thresholds.
                let floor = sensitive && requiredEvidence == nil
                    ? [0.020, 0.035, 0.08][c] : noiseFloor[c]
                // When a baseline exists, no nonnegative center and scale
                // at least floor can give a positive strength here. Sparse
                // text keeps its distinct no-baseline fallback.
                if value <= floor, c != 2 || global[c] != nil { continue }
                let history = buckets[previousStart..<previousEnd].compactMap { $0.values[c] }
                if history.count >= 8 {
                    // If strictly more than half of the preceding values are
                    // within floor or above the observed value, their median
                    // cannot produce a positive strength. An even split is
                    // NOT sufficient. Subtract exactly as the score does.
                    var lower = 0
                    for prior in history where value - prior > floor { lower += 1 }
                    if 2 * lower < history.count { continue }
                }
                let b = history.count >= 8 ? baseline(history) : global[c]
                if let b {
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
            // Multiple channel maxima in a pooled bucket may have different
            // PTS. Try each distinct qualifying anchor in chronological order.
            var anchors: [Double] = []
            for c in 0..<3 where strengths[i][c] >= 0.45 {
                let t = bucket.times[c]
                if !anchors.contains(t) { anchors.append(t) }
            }
            for anchor in anchors.sorted() {
                // A bucket member follows its first observation by <.25 s.
                // Keep a conservative bucket envelope, then use actual PTS
                // for every channel distance, including the anchor's bucket.
                while left < i && anchor - buckets[left].time > 1 { left += 1 }
                right = max(right, i + 1)
                while right < buckets.count && buckets[right].time - anchor <= 0.65 { right += 1 }
                var aligned = [Double](repeating: 0, count: 3)
                for j in left..<right {
                    for c in 0..<3 where strengths[j][c] > 0 {
                        let distance = abs(buckets[j].times[c] - anchor)
                        guard distance <= 0.65 else { continue }
                        let weight = 1 - 0.5 * distance / 0.65
                        aligned[c] = max(aligned[c], weight * strengths[j][c])
                    }
                }
                let cues = (0..<3).filter { aligned[$0] >= 0.45 }.map { channels[$0] }
                guard cues.count >= 2 else { continue }
                if let requiredEvidence, !cues.contains(requiredEvidence) { continue }
                let ordered = aligned.sorted(by: >)
                let score = 0.5 * ordered[0] + 0.4 * ordered[1] + 0.1 * ordered[2]
                let start = max(0, anchor - 3), end = min(duration, anchor + 2)
                guard end > start else { continue }
                // Refuse overlaps with strict cuts before sensitive candidate
                // suppression, so a rejected overlap cannot hide a valid extra.
                guard !protected.contains(where: { $0.start < end && start < $0.end }) else { continue }
                candidates.append(.init(start: start, end: end, peakTime: anchor,
                                        score: score, evidence: cues))
            }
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
                    if let v = values[c], result[last].values[c].map({ v > $0 }) ?? true {
                        result[last].values[c] = v
                        result[last].times[c] = sample.time
                    }
                }
            } else {
                result.append(.init(time: sample.time, values: values,
                                    times: [Double](repeating: sample.time, count: 3)))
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
