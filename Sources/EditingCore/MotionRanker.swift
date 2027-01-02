// SPDX-License-Identifier: MIT
import Foundation

/// A separate review policy for busy-looking visual segments, independent
/// of audio or OCR. No claim about events, kills, semantic understanding or
/// virality. Requires repeated measured motion and enough observation coverage.
public enum MotionRanker {
    private struct Bin {
        let value: Double
        let time: Double
    }

    /// Half-second bins match the long-source native sampling cadence.
    /// Rank bounded 2–5 second windows, then suppress overlapping intervals.
    /// Missing frames are unknown (not zero, not activity), and repeated
    /// observations in the same bin cannot manufacture extra temporal support.
    public static func suggestions(from samples: [HighlightSample], duration: Double,
                                   limit: Int = 16) -> [HighlightSuggestion] {
        guard duration.isFinite, duration >= 2, duration <= EvidenceTape.maximumDuration,
              samples.count <= EvidenceTape.maximumSamples, limit > 0 else { return [] }
        let count = Int(ceil(duration * 2))
        var bins = [Bin?](repeating: nil, count: count)
        for sample in samples {
            guard sample.time.isFinite, sample.time >= 0, sample.time < duration,
                  let motion = sample.sceneActivity, motion.isFinite, (0...1).contains(motion) else { continue }
            let i = min(count - 1, Int(sample.time * 2))
            if let prior = bins[i], prior.value > motion || (prior.value == motion && prior.time <= sample.time) { continue }
            bins[i] = Bin(value: motion, time: sample.time)
        }
        var candidates: [HighlightSuggestion] = []
        // 5s windows alternate by 2.5s, so motion near a window boundary can
        // still be captured in a whole candidate. A final short window is legal.
        for first in stride(from: 0, to: count, by: 5) {
            let last = min(count, first + 10)
            let start = Double(first) / 2
            let end = min(duration, Double(last) / 2)
            guard end - start >= 2 else { continue }
            // The final bin may cover only a fraction of half a second.
            // Weight expected/observed/active support by its actual extent;
            // otherwise even one extra project tick changes both quotas.
            var expected = 0.0, observed = 0.0, active = 0.0, sum = 0.0
            var peak: Bin?
            for i in first..<last {
                let weight = min(1, max(0, (end - Double(i) / 2) * 2))
                expected += weight
                guard let bin = bins[i] else { continue }
                observed += weight
                sum += bin.value * weight
                if bin.value >= 0.045 {
                    active += weight
                    if peak.map({ bin.value > $0.value || (bin.value == $0.value && bin.time < $0.time) }) ?? true {
                        peak = bin
                    }
                }
            }
            guard observed >= max(3, 0.65 * expected),
                  active >= max(2, 0.4 * expected) else { continue }
            // Prefer repeated activity to an isolated high peak. Divide by
            // expected duration so missing bins cannot count as full support.
            let mean = sum / expected
            guard mean >= 0.025, let peak else { continue }
            let coverage = active / expected
            let score = min(1, 0.75 * mean + 0.25 * coverage)
            candidates.append(.init(start: start, end: end, peakTime: peak.time,
                                    score: score, evidence: [.motion]))
        }
        candidates.sort { a, b in
            a.score == b.score ? a.start < b.start : a.score > b.score
        }
        var accepted: [HighlightSuggestion] = []
        for candidate in candidates {
            guard !accepted.contains(where: { $0.start < candidate.end && candidate.start < $0.end }) else { continue }
            accepted.append(candidate)
            if accepted.count >= min(limit, 16) { break }
        }
        return accepted
    }
}
