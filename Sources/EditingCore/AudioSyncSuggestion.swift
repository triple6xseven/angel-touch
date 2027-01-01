// SPDX-License-Identifier: MIT
import Foundation

/// A sparse, first-track, fully observed 20ms RMS scan. The caller must use
/// AudioEvidence.beatSamples (or equivalent real complete PCM bins), not a
/// quarter-second highlight scan or a waveform thumbnail. Identity must be
/// revalidated by the host across asynchronous scans and before any edit.
public struct AudioSyncScan: Equatable, Sendable {
    public let assetID: UUID
    public let sourceStartTicks: Int64
    public let durationTicks: Int64
    public let bins: [Double?]
    public static let ticksPerBin: Int64 = 12

    public enum Issue: Error, Equatable { case invalidRange, invalidObservation }

    public init(assetID: UUID, sourceStartTicks: Int64, durationTicks: Int64,
                observations: [HighlightSample]) throws {
        guard sourceStartTicks >= 0, (12...180_000).contains(durationTicks),
              !sourceStartTicks.addingReportingOverflow(durationTicks).overflow,
              observations.count <= 15_000 else { throw Issue.invalidRange }
        try Task.checkCancellation()
        let count = Int(durationTicks / Self.ticksPerBin)
        let trailing = durationTicks % Self.ticksPerBin
        var bins = [Double?](repeating: nil, count: count)
        var seen = Set<Int>()
        for (ordinal, sample) in observations.enumerated() {
            if ordinal % 128 == 0 { try Task.checkCancellation() }
            let time = sample.time
            guard time.isFinite, time >= 0, time < Double(durationTicks)/600,
                  sample.sceneActivity == nil, sample.textEvidence == nil,
                  let rms = sample.audioRMS, rms.isFinite, (0...1).contains(rms) else {
                throw Issue.invalidObservation
            }
            let index = Int((time * 50).rounded(.down))
            let center = index == count && trailing > 0
                ? (Double(count * 12) + Double(trailing)/2)/600
                : (Double(index * 12) + 6)/600
            guard abs(time - center) <= 1e-8, seen.insert(index).inserted else {
                throw Issue.invalidObservation
            }
            if index < count { bins[index] = rms }
            else if !(index == count && trailing > 0) { throw Issue.invalidObservation }
        }
        try Task.checkCancellation()
        self.assetID = assetID
        self.sourceStartTicks = sourceStartTicks
        self.durationTicks = durationTicks
        self.bins = bins
    }
}

/// A review proposal, NOT audio identity, a confidence probability, sample
/// accuracy or an editing operation. Correlated energy can be unrelated PCM.
public enum AudioSyncSuggestion {
    public static let maximumLagBins = 250
    public static let windowBins = 100
    public static let maximumPairSlots = 3 * (2 * maximumLagBins + 1) * windowBins

    public enum Refusal: Equatable, Sendable {
        case sameSource, insufficientRange, incompleteCoverage, insufficientVariation,
             weakEvidence, ambiguous, searchBoundary, inconsistentLag
    }

    public struct WindowEvidence: Equatable, Sendable {
        public let referenceStartBin: Int
        public let pairedBins: Int
        public let correlation: Double
        public let runnerUpCorrelation: Double
    }

    public struct Proposal: Equatable, Sendable {
        public let referenceAssetID: UUID
        public let candidateAssetID: UUID
        public let referenceStartTicks: Int64
        public let candidateStartTicks: Int64
        public let referenceDurationTicks: Int64
        public let candidateDurationTicks: Int64
        /// reference[i] corresponds to candidate[i + lagBins].
        public let lagBins: Int
        /// Relative placement of selected scan starts; NOT a new clip start.
        public var candidateRangeStartOffsetTicks: Int64 { -Int64(lagBins) * AudioSyncScan.ticksPerBin }
        public let windows: [WindowEvidence]
        public let inspectedPairSlots: Int
    }

    public enum Result: Equatable, Sendable {
        case proposal(Proposal)
        case refused(Refusal)
    }

    private struct Moments {
        var count = 0
        var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0
        mutating func add(_ a: Double, _ b: Double) {
            count += 1; x += a; y += b; xx += a*a; yy += b*b; xy += a*b
        }
        var varied: Bool {
            guard count > 0 else { return false }
            let n = Double(count)
            // Minimum RMS standard deviation .02 on BOTH scans.
            return xx/n - (x/n)*(x/n) >= 0.0004 && yy/n - (y/n)*(y/n) >= 0.0004
        }
        var correlation: Double? {
            guard varied else { return nil }
            let n = Double(count)
            let divisor = sqrt((xx - x*x/n) * (yy - y*y/n))
            guard divisor.isFinite, divisor > 0 else { return nil }
            return min(1, max(-1, (xy - x*y/n)/divisor))
        }
    }

    private struct Score {
        let lag: Int
        let correlation: Double
        let paired: Int
    }

    public static func analyze(reference: AudioSyncScan, candidate: AudioSyncScan) throws -> Result {
        try Task.checkCancellation()
        guard reference.assetID != candidate.assetID else { return .refused(.sameSource) }
        let margin = maximumLagBins
        // Every searched lag has all 100 slots in each fixed window. No
        // varying overlap lengths and no window chosen using the scores.
        let first = margin
        let end = min(reference.bins.count, candidate.bins.count) - margin
        guard end - first >= 3 * windowBins else { return .refused(.insufficientRange) }
        let last = end - windowBins
        let starts = [first, first + (last-first)/2, last]
        var winners: [Int] = []
        var evidence: [WindowEvidence] = []
        var inspected = 0
        for start in starts {
            var scores: [Score] = []
            for lag in -margin...margin {
                try Task.checkCancellation()
                var moments = Moments()
                for i in start..<(start+windowBins) {
                    inspected += 1
                    if let a = reference.bins[i], let b = candidate.bins[i+lag] { moments.add(a,b) }
                }
                // Refuse rather than ignoring an unmeasurable competing lag.
                // Unknown samples cannot be treated as silence or zero score.
                guard moments.count >= 80 else { return .refused(.incompleteCoverage) }
                if let score = moments.correlation {
                    scores.append(Score(lag: lag, correlation: score, paired: moments.count))
                }
            }
            scores.sort { a,b in
                a.correlation == b.correlation ? a.lag < b.lag : a.correlation > b.correlation
            }
            guard let best = scores.first, scores.count >= 2 else { return .refused(.insufficientVariation) }
            guard best.correlation >= 0.85 else { return .refused(.weakEvidence) }
            guard abs(best.lag) != margin else { return .refused(.searchBoundary) }
            let runnerUp = scores[1]
            guard best.correlation - runnerUp.correlation >= 0.10 else { return .refused(.ambiguous) }
            // A shared click can dominate whole-window Pearson even when both
            // signals vary independently elsewhere. Require local agreement
            // in at least three disjoint quarters of the winning window.
            var informative = 0, corroborating = 0
            for quarter in 0..<4 {
                var moments = Moments()
                for i in (start+quarter*25)..<(start+(quarter+1)*25) {
                    if let a = reference.bins[i], let b = candidate.bins[i+best.lag] { moments.add(a,b) }
                }
                if moments.count >= 20, let correlation = moments.correlation {
                    informative += 1
                    if correlation >= 0.85 { corroborating += 1 }
                }
            }
            guard informative >= 3 else { return .refused(.insufficientVariation) }
            guard corroborating >= 3 else { return .refused(.weakEvidence) }
            winners.append(best.lag)
            evidence.append(.init(referenceStartBin: start, pairedBins: best.paired,
                                  correlation: best.correlation, runnerUpCorrelation: runnerUp.correlation))
        }
        try Task.checkCancellation()
        guard winners.allSatisfy({ $0 == winners[0] }) else { return .refused(.inconsistentLag) }
        return .proposal(.init(referenceAssetID: reference.assetID, candidateAssetID: candidate.assetID,
            referenceStartTicks: reference.sourceStartTicks, candidateStartTicks: candidate.sourceStartTicks,
            referenceDurationTicks: reference.durationTicks, candidateDurationTicks: candidate.durationTicks,
            lagBins: winners[0], windows: evidence, inspectedPairSlots: inspected))
    }
}
