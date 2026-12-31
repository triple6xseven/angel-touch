// SPDX-License-Identifier: MIT
import Foundation

/// Unweighted digital measurements of a complete interleaved stream.
/// These are sample peaks and RMS. No claim about true peak, loudness,
/// listening level or perceptual quality is made.
public struct SoundSignal: Equatable, Sendable {
    public private(set) var samples: Int64 = 0
    public private(set) var peak: Double = 0
    private var squares: Double = 0

    public init() {}

    public var peakDB: Double? { peak > 0 ? 20 * log10(peak) : nil }
    public var rmsDB: Double? {
        samples > 0 && squares > 0 ? 10 * log10(squares / Double(samples)) : nil
    }

    /// Reject a whole chunk if even one decoded value is invalid. No arrays
    /// are retained. The shaper can run while streaming PCM to the encoder.
    public mutating func add(_ pcm: UnsafeBufferPointer<Float>) throws {
        guard !pcm.isEmpty, let base = pcm.baseAddress, samples <= Int64.max - Int64(pcm.count) else {
            throw SoundConversionPlan.Issue.verification
        }
        var high = 0.0, sum = 0.0
        for position in 0..<pcm.count {
            let value = Double(base[position])
            high = max(high, abs(value))
            sum += value * value
        }
        guard high.isFinite, sum.isFinite, (squares + sum).isFinite else {
            throw SoundConversionPlan.Issue.verification
        }
        peak = max(peak, high)
        squares += sum
        samples += Int64(pcm.count)
    }

    public struct Comparison: Equatable, Sendable {
        public let input: SoundSignal
        public let output: SoundSignal
        public init(input: SoundSignal, output: SoundSignal) throws {
            guard input.samples > 0, input.samples == output.samples else { throw SoundConversionPlan.Issue.verification }
            self.input = input
            self.output = output
        }
    }
}
