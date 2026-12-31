// SPDX-License-Identifier: MIT
import Foundation

/// Interleaved Float32 input and output on the original sample clock. An
/// instance owns one stream. Call finish once after the last source buffer.
/// A callback may use its pointer only until it returns.
public struct SoundEqualizerFilter: Sendable {
    private typealias Frame = SIMD2<Double>
    private typealias Issue = SoundEqualizer.Issue
    private static let maximumFrames = 16_384
    private static let ceiling = pow(10.0, -1.0 / 20)  // sample peak, −1 dBFS

    public private(set) var preLimiterPeak: Double = 0
    public private(set) var maximumReductionDB: Double = 0

    private let channels: Int
    private let gain: Double
    private var sections: [Section]
    private var limiter: Limiter
    private var output: [Float] = []
    private var closed = false
    private var phase: UInt8 = 0

    public init(settings: SoundEqualizer, sampleRate: Int, channels: Int) throws {
        guard settings.supported(at: sampleRate), (1...2).contains(channels) else {
            throw Issue.unsupportedFormat
        }
        self.channels = channels
        gain = Double(settings.gainPercent) / 100
        sections = zip(SoundEqualizer.bands, settings.levels).compactMap { hz, db in
            db == 0 ? nil : Section(frequency: hz, decibels: db, rate: sampleRate)
        }
        limiter = Limiter(rate: sampleRate)
        output.reserveCapacity(channels * Self.maximumFrames)
    }

    /// Reject malformed chunks before moving either filter state. A failed
    /// sink or interrupted render cannot be resumed with a different sink.
    public mutating func process(_ pcm: UnsafeBufferPointer<Float>,
                                 emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        guard !closed else { throw Issue.closed }
        closed = true
        try Task.checkCancellation()
        guard pcm.count <= Self.maximumFrames * channels, pcm.count % channels == 0,
              pcm.allSatisfy({ $0.isFinite }) else { throw Issue.invalidSamples }
        output.removeAll(keepingCapacity: true)
        for start in stride(from: 0, to: pcm.count, by: channels) {
            if phase == 0 {
                try Task.checkCancellation()
                for i in sections.indices { sections[i].flushDenormals() }
            }
            phase &+= 1
            var frame = Frame(Double(pcm[start]), channels == 2 ? Double(pcm[start + 1]) : 0)
            for i in sections.indices { frame = sections[i].apply(frame) }
            frame *= gain
            guard frame.x.isFinite && frame.y.isFinite else { throw Issue.invalidSamples }
            let peak = max(abs(frame.x), abs(frame.y))
            preLimiterPeak = max(preLimiterPeak, peak)
            let ready = limiter.push(frame, peak: peak)
            append(ready)
        }
        try send(emit)
        closed = false
    }

    public mutating func finish(emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        guard !closed else { throw Issue.closed }
        closed = true
        try Task.checkCancellation()
        output.removeAll(keepingCapacity: true)
        // Advance only the detector. No extra EQ tail or leading silence.
        let remaining = limiter.delay
        for _ in 0..<remaining {
            let ready = limiter.push(.zero, peak: 0)
            append(ready)
        }
        try send(emit)
    }

    private mutating func append(_ pair: Frame?) {
        guard let pair else { return }
        output.append(Float(pair.x))
        if channels == 2 { output.append(Float(pair.y)) }
    }

    private mutating func send(_ emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        try Task.checkCancellation()
        // The largest peak reaches its own full attenuation. Averaging and
        // release cannot require more attenuation than that maximum.
        if preLimiterPeak > Self.ceiling { maximumReductionDB = 20 * log10(preLimiterPeak / Self.ceiling) }
        if !output.isEmpty { try output.withUnsafeBufferPointer(emit) }
    }

    /// Peaking filter, Q = 1, normalized for transposed direct form II.
    /// https://www.w3.org/TR/audio-eq-cookbook/ (peakingEQ)
    /// Each SIMD lane stores a separate channel's feedback history.
    private struct Section: Sendable {
        let b0, b1, b2, a2: Double
        var first: Frame = .zero
        var second: Frame = .zero

        init(frequency: Int, decibels: Int, rate: Int) {
            let omega = 2 * Double.pi * Double(frequency) / Double(rate)
            let amplitude = pow(10.0, Double(decibels) / 40)
            let alpha = sin(omega) * 0.5
            let a0 = 1 + alpha / amplitude
            b0 = (1 + alpha * amplitude) / a0
            b1 = -2 * cos(omega) / a0
            b2 = (1 - alpha * amplitude) / a0
            a2 = (1 - alpha / amplitude) / a0
        }

        mutating func apply(_ value: Frame) -> Frame {
            let result = value * b0 + first
            first = (value - result) * b1 + second  // a1 == b1
            second = value * b2 - result * a2
            return result
        }

        mutating func flushDenormals() {
            for i in 0..<2 where abs(first[i]) < 1e-60 && abs(second[i]) < 1e-60 {
                first[i] = 0
                second[i] = 0
            }
        }
    }

    /// A frame waits D samples. Its peak belongs to every trailing maximum
    /// from t through t+D. The mean log attenuation of those D+1 windows
    /// therefore covers that peak, with a ramp before it. This also handles
    /// overlapping peaks of unequal height without a scan per sample.
    private struct Limiter: Sendable {
        struct Entry: Sendable {
            var frame: Frame = .zero
            var required: Double = 0
            var window: Double = 0
        }

        private let release: Double
        private var envelope = 0.0
        private var history: [Entry]
        private var peaks: [Int]
        private var first = 0
        private var count = 0
        private var slot = 0
        private var filled = 0
        private var sum = 0.0
        private var nonzero = 0
        let delay: Int

        init(rate: Int) {
            delay = Int((Double(rate) * 0.005).rounded())
            release = exp(-1 / (0.080 * Double(rate)))
            history = [Entry](repeating: Entry(), count: delay + 1)
            peaks = [Int](repeating: 0, count: delay + 1)
        }

        mutating func push(_ frame: Frame, peak: Double) -> Frame? {
            let width = history.count
            let required = peak > SoundEqualizerFilter.ceiling ? log(peak / SoundEqualizerFilter.ceiling) : 0
            // A monotone queue of ring indices. Each entry leaves once,
            // either on expiry or when dominated by a later, stronger peak.
            if count > 0 && peaks[first] == slot {
                first = (first + 1) % width
                count -= 1
            }
            if required > 0 {
                while count > 0 {
                    let last = peaks[(first + count - 1) % width]
                    if history[last].required > required { break }
                    count -= 1
                }
                peaks[(first + count) % width] = slot
                count += 1
            }
            if history[slot].window > 0 {
                sum -= history[slot].window
                nonzero -= 1
                if nonzero == 0 { sum = 0 }
            }
            history[slot] = Entry(frame: frame, required: required)
            if count > 0 {
                let maximum = history[peaks[first]].required
                history[slot].window = maximum
                sum += maximum
                nonzero += 1
            }
            slot = (slot + 1) % width
            filled = min(filled + 1, width)
            guard filled == width else { return nil }

            let next = history[slot]
            // 'required' is a final lower bound against floating point
            // roundoff. One gain for both channels preserves the stereo image.
            envelope = max(next.required, sum / Double(width), envelope * release)
            if envelope < 1e-14 { envelope = 0 }
            return envelope == 0 ? next.frame : next.frame * exp(-envelope)
        }
    }
}
