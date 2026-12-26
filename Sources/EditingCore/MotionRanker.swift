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
            let observed = bins[first..<last].compactMap { $0 }
            let expected = last - first
            let active = observed.filter { $0.value >= 0.045 }
            guard observed.count >= max(3, Int(ceil(0.65 * Double(expected)))),
                  active.count >= max(2, Int(ceil(0.4 * Double(expected)))) else { continue }
            // Prefer repeated activity to an isolated high peak. Divide by
            // all expected bins so sparse evidence cannot score as complete.
            let mean = observed.reduce(0.0) { $0 + $1.value } / Double(expected)
            guard mean >= 0.025,
                  let peak = active.max(by: { a, b in
                      a.value == b.value ? a.time > b.time : a.value < b.value
                  })
            else { continue }
            let coverage = Double(active.count) / Double(expected)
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
