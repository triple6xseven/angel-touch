// SPDX-License-Identifier: MIT
import Foundation

/// Conservative, review-only pacing for recorded media. Unlike the highlight
/// ranker, this proposes which ranges to KEEP; it does not detect game events.
public enum PacingPlanner {
    private static let audioBinWidth = 0.25
    private static let longClipThreshold = 120.0
    private static let quietAudio = 0.025
    private static let quietMotion = 0.05
    private static let minimumQuiet = 1.25
    private static let context = 0.25
    private static let minimumRemoved = 0.75
    private static let maximumWindows = 64

    private struct Bin {
        var audio: Double?
        var motion: Double?
        var text: Double?
        var unavailable = false
        // A 2Hz long-clip motion observation covers one half-second, but the
        // audio adapter still emits quarter-second bins. Never let a duplicate
        // audio reading from just one quarter stand in for the missing other.
        var audioCoverage: UInt8 = 0

        func quiet(requiredAudio: UInt8) -> Bool {
            !unavailable && (audioCoverage & requiredAudio) == requiredAudio
                && (audio.map { $0 <= PacingPlanner.quietAudio } ?? false)
                && (motion.map { $0 <= PacingPlanner.quietMotion } ?? false)
                && (text ?? 0) == 0
        }
        var active: Bool {
            (audio ?? 0) > PacingPlanner.quietAudio
                || (motion ?? 0) > PacingPlanner.quietMotion || (text ?? 0) > 0
        }
        var activity: Double {
            max(audio ?? 0, motion ?? 0, text ?? 0)
        }
    }

    private struct Interval {
        let start: Double
        let end: Double
        var length: Double { end - start }
    }

    /// Returns chronological, nonoverlapping keep windows relative to the tape.
    /// A removal requires a contiguous run of at least 1.25s of *both-known*
    /// low audio RMS (<= 0.025) and motion (<= 0.05). Keep 250ms of context at
    /// each boundary, and only remove the interior if it is at least 750ms.
    /// Matches the native video sampler: 250ms bins through 120s; 500ms for
    /// longer clips. In each 500ms bin both constituent audio quarters must
    /// be observed (only one for a final interval of 250ms or less), along
    /// with motion in that same half-second. Missing evidence is never quiet.
    /// Positive event text also protects a bin. All-quiet/unknown-only media and no-op plans
    /// yield [] instead of manufacturing an edit. These remain suggestions:
    /// sparse measurements cannot establish what happens between samples.
    ///
    /// The score is a time-weighted observed activity/coverage measure in
    /// 0...1, not a probability or a reason to discard a keep window. Unknown
    /// activity contributes nothing to score but is retained in the windows.
    /// `evidence` is deliberately empty because no highlight event is claimed.
    public static func suggestions(from tape: EvidenceTape) -> [HighlightSuggestion] {
        let duration = tape.duration
        guard duration.isFinite, duration > 0, duration <= EvidenceTape.maximumDuration else { return [] }
        let halfSeconds = duration > longClipThreshold
        let binWidth = halfSeconds ? 0.5 : audioBinWidth
        var bins = [Bin](repeating: Bin(), count: Int(ceil(duration / binWidth)))

        // Pool *within* the sampler-aligned interval only; never spread a
        // sample into adjacent unobserved bins. Separate audio/motion readings
        // combine; repeated readings use maxima so quiet duplicates cannot hide activity.
        for observation in tape.samples {
            guard observation.time.isFinite, observation.time >= 0, observation.time < duration else { continue }
            let index = min(bins.count - 1, Int(observation.time / binWidth))
            let audio = valid(observation.audioRMS)
            let motion = valid(observation.sceneActivity)
            let text = valid(observation.textEvidence)
            if audio == nil && motion == nil && text == nil {
                // The native motion sampler emits an explicit all-unavailable
                // row for rejected/uncertain transitions. Preserve that bin
                // even if another observation also supplied low values.
                bins[index].unavailable = true
            }
            if let audio {
                bins[index].audio = max(bins[index].audio ?? audio, audio)
                let secondQuarter = halfSeconds && observation.time >= Double(index) * binWidth + audioBinWidth
                bins[index].audioCoverage |= secondQuarter ? 2 : 1
            }
            if let motion { bins[index].motion = max(bins[index].motion ?? motion, motion) }
            if let text { bins[index].text = max(bins[index].text ?? text, text) }
        }
        // Silence alone does not establish that there is useful material to
        // keep; never suggest cutting most of such a recording automatically.
        guard bins.contains(where: { $0.active }) else { return [] }

        func isQuiet(_ index: Int) -> Bool {
            let start = Double(index) * binWidth
            let end = min(duration, start + binWidth)
            let required: UInt8 = halfSeconds && end > start + audioBinWidth ? 3 : 1
            return bins[index].quiet(requiredAudio: required)
        }

        var cuts: [Interval] = []
        var i = 0
        while i < bins.count {
            guard isQuiet(i) else { i += 1; continue }
            let first = i
            while i < bins.count && isQuiet(i) { i += 1 }
            let start = Double(first) * binWidth
            let end = min(duration, Double(i) * binWidth)
            guard end - start >= minimumQuiet else { continue }
            let cut = Interval(start: start + context, end: end - context)
            guard cut.length >= minimumRemoved else { continue }
            cuts.append(cut)
        }
        guard !cuts.isEmpty else { return [] }

        // Every removed interior gap separates two keep windows. If the UI's
        // representable range count would overflow, remove only the largest
        // gaps. Dropping smaller *removals* adds material back, unlike dropping
        // a keep window. Ties deliberately favor earlier gaps for determinism.
        if cuts.count >= maximumWindows {
            cuts.sort { lhs, rhs in
                lhs.length == rhs.length ? lhs.start < rhs.start : lhs.length > rhs.length
            }
            cuts = Array(cuts.prefix(maximumWindows - 1)).sorted { $0.start < $1.start }
        }

        var keep: [HighlightSuggestion] = []
        keep.reserveCapacity(cuts.count + 1)
        var cursor = 0.0
        for cut in cuts {
            keep.append(window(from: cursor, to: cut.start, bins: bins, binWidth: binWidth))
            cursor = cut.end
        }
        keep.append(window(from: cursor, to: duration, bins: bins, binWidth: binWidth))
        return keep
    }

    private static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, (0...1).contains(value) else { return nil }
        return value
    }

    private static func window(from start: Double, to end: Double, bins: [Bin], binWidth: Double) -> HighlightSuggestion {
        // Cut construction pads both edges, so every retained interval is
        // strictly positive and the final one ends exactly at tape.duration.
        let first = max(0, Int(start / binWidth))
        let last = min(bins.count, Int(ceil(end / binWidth)))
        var observed = 0.0
        for index in first..<last {
            let left = max(start, Double(index) * binWidth)
            let right = min(end, Double(index + 1) * binWidth)
            // Explicitly unreliable bins contribute no activity to the score.
            if right > left, !bins[index].unavailable {
                observed += (right - left) * bins[index].activity
            }
        }
        return HighlightSuggestion(start: start, end: end, peakTime: start + (end - start) * 0.5,
                                   score: min(1, max(0, observed / (end - start))), evidence: [])
    }
}
