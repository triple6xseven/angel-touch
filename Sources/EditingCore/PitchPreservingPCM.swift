// SPDX-License-Identifier: MIT
import Foundation

/// A contiguous constant-rate region on the canonical 48 kHz stereo clock.
/// Source identity, gain and continuity are explicit so a purely editorial
/// Split can be coalesced before initializing a stateful DSP. This is an
/// experimental lossless-PCM boundary, not a production export contract.
public struct PitchPCMIsland: Equatable, Sendable {
    public let assetID: UUID
    public let source: Range<Int64>
    public let timeline: Range<Int64>
    public let gain: Float

    public init?(assetID: UUID, source: Range<Int64>, timeline: Range<Int64>, gain: Float = 1) {
        guard source.lowerBound >= 0, !source.isEmpty, source.upperBound <= 48_000 * 28_800,
              timeline.lowerBound >= 0, !timeline.isEmpty,
              timeline.upperBound <= DeterministicPCMSpan.maximumOutputFrames,
              gain.isFinite, (0...1).contains(gain),
              source.count <= timeline.count * 4, timeline.count <= source.count * 4 else { return nil }
        self.assetID = assetID; self.source = source; self.timeline = timeline; self.gain = gain
    }

    /// The caller must pass one ordered lane with identical effect policy.
    /// No merging across actual gaps, rate/gain/source changes or overlaps.
    public static func coalesce(_ ordered: [Self]) -> [Self] {
        var result: [Self] = []
        for next in ordered {
            if let last = result.last, last.assetID == next.assetID, last.gain == next.gain,
               last.source.upperBound == next.source.lowerBound,
               last.timeline.upperBound == next.timeline.lowerBound,
               Int64(last.source.count) * Int64(next.timeline.count) ==
                    Int64(next.source.count) * Int64(last.timeline.count),
               let merged = Self(assetID: last.assetID,
                                 source: last.source.lowerBound..<next.source.upperBound,
                                 timeline: last.timeline.lowerBound..<next.timeline.upperBound,
                                 gain: last.gain) {
                result[result.count - 1] = merged
            } else {
                result.append(next)
            }
        }
        return result
    }
}

/// A bounded, deterministic waveform-similarity overlap/add experiment.
/// The technical output request size never sets a DSP grain boundary.
/// Analysis positions are anchored to both physical source and authored
/// output endpoints; intermediate grains may adjust by up to 10 ms for
/// phase continuity. This does not claim exact transient timing, formant
/// preservation, or artefact-free speech/music for every source or rate.
/// Short non-unity islands are refused, not padded or silently converted.
public struct PitchPreservingPCMStream: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case shortIsland, invalidRequest, incompleteSource, invalidSample, invalidState
    }
    public static let grainFrames = 1920
    public static let hopFrames = 960
    public static let searchFrames = 480
    public static let maximumRequestFrames = 4096
    public static let maximumReadFrames = grainFrames + 2 * searchFrames
    public let island: PitchPCMIsland
    public private(set) var emittedFrames: Int64 = 0
    public var isComplete: Bool { emittedFrames == Int64(island.timeline.count) }
    private var nextGrain: Int64 = 0
    private var previousSource: Int64?
    private var sums: [Double] = []
    private var weights: [Double] = []
    private var ready: [Float] = []
    private var readyOffset = 0
    private var finishedGrains = false
    private var failed = false

    public init(island: PitchPCMIsland) throws {
        if island.source.count != island.timeline.count {
            guard island.source.count > Self.grainFrames, island.timeline.count > Self.grainFrames
            else { throw Failure.shortIsland }
        }
        self.island = island
    }

    /// Returns at most the caller's requested number of interleaved stereo
    /// frames, and exactly the remaining authored length on the final call.
    /// After any source failure this stream is invalid and must be discarded.
    /// Retry starts a new stream instead of exposing half-consumed DSP state.
    public mutating func renderNext(maxFrames: Int,
                                    read: (Range<Int64>) throws -> [Float]) throws -> [Float] {
        guard !failed else { throw Failure.invalidState }
        guard (1...Self.maximumRequestFrames).contains(maxFrames) else { throw Failure.invalidRequest }
        if isComplete { return [] }
        let count = min(maxFrames, Int(Int64(island.timeline.count) - emittedFrames))
        do {
            if island.source.count == island.timeline.count {
                let start = island.source.lowerBound + emittedFrames
                let block = try checkedRead(start..<(start + Int64(count)), read: read)
                emittedFrames += Int64(count)
                return block.map { $0 * island.gain }
            }
            var output: [Float] = []
            output.reserveCapacity(count * 2)
            while output.count < count * 2 {
                if readyOffset == ready.count {
                    guard !finishedGrains else { throw Failure.invalidState }
                    try advanceGrain(read: read)
                }
                let take = min(ready.count - readyOffset, count * 2 - output.count)
                guard take > 0 else { throw Failure.invalidState }
                output.append(contentsOf: ready[readyOffset..<(readyOffset + take)])
                readyOffset += take
            }
            emittedFrames += Int64(count)
            return output
        } catch {
            failed = true
            throw error
        }
    }

    private func checkedRead(_ range: Range<Int64>, read: (Range<Int64>) throws -> [Float]) throws -> [Float] {
        guard range.lowerBound >= island.source.lowerBound, range.upperBound <= island.source.upperBound,
              range.count <= max(Self.maximumReadFrames, Self.maximumRequestFrames)
        else { throw Failure.invalidState }
        let samples = try read(range)
        guard samples.count == range.count * 2 else { throw Failure.incompleteSource }
        guard samples.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw Failure.invalidSample }
        return samples
    }

    private mutating func advanceGrain(read: (Range<Int64>) throws -> [Float]) throws {
        let grain = Self.grainFrames, hop = Self.hopFrames
        let lastOutput = Int64(island.timeline.count - grain)
        let lastSource = island.source.upperBound - Int64(grain)
        let first = nextGrain == 0, last = nextGrain == lastOutput
        let travel = UInt64(lastSource - island.source.lowerBound)
        let div = UInt64(lastOutput).dividingFullWidth(UInt64(nextGrain).multipliedFullWidth(by: travel))
        let expected = island.source.lowerBound + Int64(div.quotient)
        let low: Int64, high: Int64
        if first { low = island.source.lowerBound; high = low }
        else if last { low = lastSource; high = low }
        else {
            low = max(previousSource ?? island.source.lowerBound, expected - Int64(Self.searchFrames), island.source.lowerBound)
            high = min(lastSource, max(low, expected + Int64(Self.searchFrames)))
        }
        guard low <= high, low >= island.source.lowerBound, high <= lastSource else { throw Failure.invalidState }
        let samples = try checkedRead(low..<(high + Int64(grain)), read: read)
        let best: Int64
        if low == high { best = low }
        else { best = chooseSource(samples: samples, low: low, high: high, expected: expected) }
        previousSource = best
        if weights.count > grain || sums.count != weights.count * 2 { throw Failure.invalidState }
        if weights.count < grain {
            weights.append(contentsOf: repeatElement(0, count: grain - weights.count))
            sums.append(contentsOf: repeatElement(0, count: grain * 2 - sums.count))
        }
        let sourceOffset = Int(best - low) * 2
        for i in 0..<grain {
            let rising = i < hop
            let weight: Double
            if (first && rising) || (last && !rising) { weight = 1 }
            else {
                let phase = Double(rising ? i : grain - 1 - i) + 0.5
                let sine = sin(0.5 * .pi * phase / Double(hop))
                weight = sine * sine
            }
            sums[i * 2] += Double(samples[sourceOffset + i * 2]) * weight
            sums[i * 2 + 1] += Double(samples[sourceOffset + i * 2 + 1]) * weight
            weights[i] += weight
        }
        let next = last ? Int64(island.timeline.count) : min(nextGrain + Int64(hop), lastOutput)
        let finalize = Int(next - nextGrain)
        guard finalize > 0, finalize <= grain else { throw Failure.invalidState }
        ready = []; ready.reserveCapacity(finalize * 2); readyOffset = 0
        for i in 0..<finalize {
            let w = weights[i]
            guard w > 0, w.isFinite else { throw Failure.invalidState }
            ready.append(Float(sums[i * 2] / w) * island.gain)
            ready.append(Float(sums[i * 2 + 1] / w) * island.gain)
        }
        sums.removeFirst(finalize * 2); weights.removeFirst(finalize)
        nextGrain = next; finishedGrains = last
    }

    /// Normalized stereo correlation against the already accumulated overlap,
    /// using a fixed coarse scan then exact local refinement. Silent overlaps
    /// select the nearest authored position; deterministic ties favor the
    /// closest position, then the earliest source index.
    private func chooseSource(samples: [Float], low: Int64, high: Int64, expected: Int64) -> Int64 {
        let overlap = min(Self.hopFrames, weights.count)
        guard overlap >= 16 else { return min(high,max(low,expected)) }
        var indices: [Int] = [], reference: [Double] = [], energy = 0.0
        for i in stride(from: 0, to: overlap, by: 4) where weights[i] > 1e-6 {
            indices.append(i * 2)
            let l = sums[i * 2] / weights[i], r = sums[i * 2 + 1] / weights[i]
            reference.append(l); reference.append(r); energy += l*l+r*r
        }
        guard energy > 1e-9 else { return min(high,max(low,expected)) }
        func correlation(_ candidate: Int64) -> Double {
            let start = Int(candidate - low) * 2
            var dot = 0.0, sum = 0.0
            for (j,i) in indices.enumerated() {
                let l = Double(samples[start + i]), r = Double(samples[start + i + 1])
                dot += l*reference[j*2] + r*reference[j*2+1]; sum += l*l+r*r
            }
            return sum > 1e-9 ? dot / sqrt(sum * energy) : -1
        }
        var best = min(high,max(low,expected)), score = correlation(best)
        func consider(_ candidate: Int64) {
            let value = correlation(candidate)
            if value > score + 1e-12 ||
                (abs(value-score) <= 1e-12 && (abs(candidate-expected) < abs(best-expected) ||
                    (abs(candidate-expected) == abs(best-expected) && candidate < best))) {
                best = candidate; score = value
            }
        }
        for candidate in stride(from: low, through: high, by: 4) { consider(candidate) }
        consider(high)
        let coarse = best
        for candidate in max(low,coarse-3)...min(high,coarse+3) { consider(candidate) }
        return best
    }
}
