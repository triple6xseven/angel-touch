// SPDX-License-Identifier: MIT
import Foundation

/// An actual observed energy attack, in seconds relative to the scanned range.
/// Strength is normalized local prominence, not an event probability.
public struct BeatMarker: Equatable, Sendable {
    public let time: Double
    public let strength: Double

    public init(time: Double, strength: Double) {
        self.time = time
        self.strength = strength
    }
}

public struct BeatAnalysis: Equatable, Sendable {
    public let markers: [BeatMarker]
    /// A cadence estimate only when most supported attacks share a periodicity.
    /// Subdivision/half-time ambiguity is expected; this is not a musical score.
    public let estimatedBPM: Double?

    public init(markers: [BeatMarker], estimatedBPM: Double?) {
        self.markers = markers
        self.estimatedBPM = estimatedBPM
    }
}

/// Review-only beat guide from 20ms full-scale RMS observations. It uses no
/// audio playback, music generation, FFT, cloud model, or interpolated grid.
/// Sparse/irregular energy attacks and continuous energy are left unmarked.
public enum BeatAnalyzer {
    private static let binWidth = 0.02
    private static let maximumDuration = 300.0
    private static let maximumSamples = 15_000
    private static let minimumPeriod = 0.25 // estimated 240 BPM upper edge
    private static let maximumPeriod = 1.5  // estimated 40 BPM lower edge
    private static let refractory = 0.14
    private static let minimumAttacks = 5
    private static let maximumWindowSlots = 8
    private static let empty = BeatAnalysis(markers: [], estimatedBPM: nil)

    private struct Observation {
        let time: Double
        let level: Double
    }
    private struct Attack {
        let marker: BeatMarker
        let segment: Int
    }
    private struct Match {
        let index: Int
        let slot: Int
    }
    private struct Support {
        let matches: [Match]
        let period: Double
        let fitError: Double
        let density: Double
    }

    /// The caller supplies real 50Hz RMS bins anchored to the analyzed source
    /// interval. Ignore invalid values, never fill missing bins, and refuse
    /// input longer than 300s or more than 15,000 observations. Exact supplied
    /// timestamps are returned for supported attacks, not inferred beat times.
    /// Five or more coherent onsets must form a locally regular 40–240 BPM
    /// cadence; one skipped beat or occasional extraneous onset may be tolerated
    /// but is not synthesized. Unknown boundaries break rhythmic chains.
    public static func analyze(samples: [HighlightSample], duration: Double) -> BeatAnalysis {
        guard duration.isFinite, duration > 0, duration <= maximumDuration,
              samples.count <= maximumSamples else { return empty }
        let count = min(maximumSamples, Int(ceil(duration / binWidth)))
        var bins = [Observation?](repeating: nil, count: count)
        for sample in samples {
            guard sample.time.isFinite, sample.time >= 0, sample.time < duration,
                  let value = sample.audioRMS, value.isFinite, (0...1).contains(value) else { continue }
            let index = min(count - 1, Int(sample.time / binWidth))
            // Max pooling for duplicate readings in the same actual bin;
            // preserve the selected observation's own timestamp. A loud sample
            // is never averaged away by an unrelated quiet duplicate.
            if let old = bins[index], old.level > value || (old.level == value && old.time <= sample.time) { continue }
            bins[index] = Observation(time: sample.time, level: value)
        }
        let attacks = findAttacks(bins)
        guard attacks.count >= minimumAttacks else { return empty }

        // Find short, locally phase-coherent chains. Candidate periods come
        // only from pairs of observed onsets. Refractory spacing bounds the
        // number of seed pairs in a 3s window; each chain inspects <=8 slots
        // using binary search, so scanning remains small even for 5 minutes.
        var supporting = [Support?](repeating: nil, count: attacks.count)
        for first in attacks.indices {
            guard attacks.count - first >= minimumAttacks else { break }
            var next = first + 1
            var best: Support?
            while next < attacks.count, attacks[next].segment == attacks[first].segment {
                let elapsed = attacks[next].marker.time - attacks[first].marker.time
                if elapsed > maximumPeriod * 2 + 0.04 { break }
                // A two-interval seed absorbs alternating 20ms observation
                // quantization/jitter and can also tolerate one missing beat.
                for slots in 1...2 {
                    let period = elapsed / Double(slots)
                    guard period >= minimumPeriod - 0.02, period <= maximumPeriod + 0.02 else { continue }
                    if let support = trace(attacks, first: first, seedPeriod: period),
                       better(support, than: best) { best = support }
                }
                next += 1
            }
            if let best {
                for match in best.matches where better(best, than: supporting[match.index]) {
                    supporting[match.index] = best
                }
            }
        }
        let indexes = attacks.indices.filter { supporting[$0] != nil }
        guard indexes.count >= minimumAttacks else { return empty }
        let markers = indexes.map { attacks[$0].marker }

        // A marker can participate in many overlapping local windows; count it
        // once for the tempo estimate. If the clip changes cadence or competing
        // subdivisions have similar support, keep observed markers but omit BPM.
        let periods = indexes.compactMap { supporting[$0]?.period }.sorted()
        let middle = median(periods)
        let coherent = periods.filter { abs($0 - middle) <= max(0.025, middle * 0.06) }
        guard coherent.count >= minimumAttacks,
              Double(coherent.count) >= 0.75 * Double(periods.count) else {
            return BeatAnalysis(markers: markers, estimatedBPM: nil)
        }
        let period = coherent.reduce(0, +) / Double(coherent.count)
        let bpm = (60 / period * 10).rounded() / 10
        return BeatAnalysis(markers: markers, estimatedBPM: bpm)
    }

    private static func findAttacks(_ bins: [Observation?]) -> [Attack] {
        var result: [Attack] = []
        var runStart = 0
        var segment = 0
        var lastAttackTime: Double?
        for i in bins.indices {
            guard let current = bins[i] else {
                // No local baseline or rhythmic adjacency across unavailable
                // audio, even when the next observed sample is loud.
                runStart = i + 1
                segment += 1
                lastAttackTime = nil
                continue
            }
            guard i - runStart >= 6, let previous = bins[i - 1] else { continue }
            if let lastAttackTime, current.time - lastAttackTime < refractory { continue }
            // Every admitted level (and thus the median) is nonnegative.
            // These are necessary, not sufficient, absolute thresholds.
            // Skip allocating/sorting history only for impossible attacks.
            let rise = current.level - previous.level
            guard rise >= 0.012, current.level >= 0.025 else { continue }
            let left = max(runStart, i - 16) // up to 320ms of measured prehistory
            let history = bins[left..<i].compactMap { $0?.level }.sorted()
            guard history.count == i - left else { continue }
            let base = median(history)
            let prominence = current.level - base
            // Both a rising edge and local prominence are needed. Relative
            // terms follow changing loudness; absolute floors suppress tiny
            // noise on silence. A sustained high tone is not a repeated beat.
            guard rise >= max(0.012, base * 0.15), prominence >= max(0.025, base * 0.35) else { continue }
            let normalization = max(0.06, current.level)
            let strength = min(1, max(0, (0.7 * prominence + 0.3 * rise) / normalization))
            result.append(Attack(marker: .init(time: current.time, strength: strength), segment: segment))
            lastAttackTime = current.time
        }
        return result
    }

    private static func trace(_ attacks: [Attack], first: Int, seedPeriod: Double) -> Support? {
        let origin = attacks[first].marker.time
        let segment = attacks[first].segment
        var period = seedPeriod
        var matches = [Match(index: first, slot: 0)]
        var missed = 0
        var best: Support?
        for slot in 1..<maximumWindowSlots {
            guard let last = matches.last else { break }
            let target = origin + period * Double(slot)
            let tolerance = min(0.065, max(0.035, period * 0.09))
            if let index = nearest(attacks, after: last.index, target: target, tolerance: tolerance, segment: segment) {
                matches.append(Match(index: index, slot: slot))
                // Preserve the two-interval seed until there is enough actual
                // evidence for a new slope; a single jittery attack should not
                // pull the next expected time out of tolerance.
                if matches.count >= 3 {
                    var weightedTime = 0.0, squaredSlot = 0.0
                    for match in matches {
                        let x = Double(match.slot)
                        weightedTime += x * (attacks[match.index].marker.time - origin)
                        squaredSlot += x * x
                    }
                    period = weightedTime / squaredSlot
                }
                if let support = evaluate(attacks, matches: matches), better(support, than: best) {
                    best = support
                }
            } else {
                missed += 1
                if missed > 1 { break }
            }
        }
        return best
    }

    private static func evaluate(_ attacks: [Attack], matches: [Match]) -> Support? {
        guard let last = matches.last, matches.count >= minimumAttacks else { return nil }
        let coverage = Double(matches.count) / Double(last.slot + 1)
        let first = matches[0].index
        let origin = attacks[first].marker.time
        let density = Double(matches.count) / Double(last.index - first + 1)
        // A dense random barrage can contain a coincidental periodic subset.
        // Require most actual onsets in this time window to agree, and at most
        // one skipped expected beat; never use missed slots as markers.
        guard coverage >= 0.83, density >= 0.75 else { return nil }
        let consecutive = zip(matches, matches.dropFirst()).filter { pair in pair.1.slot == pair.0.slot + 1 }.count
        guard consecutive >= 3 else { return nil }

        // Fit a single period and phase to all matched observations. Tolerance
        // on adjacent intervals alone would also accept gradual/random drift.
        let n = Double(matches.count)
        let averageSlot = matches.reduce(0.0) { $0 + Double($1.slot) } / n
        let averageTime = matches.reduce(0.0) { $0 + attacks[$1.index].marker.time - origin } / n
        var covariance = 0.0, variance = 0.0
        for match in matches {
            let x = Double(match.slot) - averageSlot
            covariance += x * ((attacks[match.index].marker.time - origin) - averageTime)
            variance += x * x
        }
        guard variance > 0 else { return nil }
        let period = covariance / variance
        guard period >= minimumPeriod - 1e-8, period <= maximumPeriod + 1e-8 else { return nil }
        let phase = averageTime - averageSlot * period
        var sumSquares = 0.0, maximumError = 0.0
        for match in matches {
            let error = abs(attacks[match.index].marker.time - origin - (phase + period * Double(match.slot)))
            maximumError = max(maximumError, error)
            sumSquares += error * error
        }
        let rms = sqrt(sumSquares / n)
        guard maximumError <= min(0.045, max(0.025, period * 0.08)), rms <= 0.022 else { return nil }
        return Support(matches: matches, period: period, fitError: rms, density: density)
    }

    private static func nearest(_ attacks: [Attack], after index: Int, target: Double,
                                tolerance: Double, segment: Int) -> Int? {
        var lo = index + 1, hi = attacks.count
        let leftEdge = target - tolerance
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if attacks[mid].marker.time < leftEdge { lo = mid + 1 } else { hi = mid }
        }
        var best: Int?
        while lo < attacks.count, attacks[lo].marker.time <= target + tolerance {
            guard attacks[lo].segment == segment else { break }
            if let old = best {
                if abs(attacks[lo].marker.time - target) < abs(attacks[old].marker.time - target) { best = lo }
            } else { best = lo }
            lo += 1
        }
        return best
    }

    private static func better(_ candidate: Support, than prior: Support?) -> Bool {
        guard let prior else { return true }
        if candidate.matches.count != prior.matches.count { return candidate.matches.count > prior.matches.count }
        if candidate.density != prior.density { return candidate.density > prior.density }
        if candidate.fitError != prior.fitError { return candidate.fitError < prior.fitError }
        return candidate.period < prior.period
    }

    private static func median(_ sorted: [Double]) -> Double {
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) * 0.5 : sorted[mid]
    }
}
