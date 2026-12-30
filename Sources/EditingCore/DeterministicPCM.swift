// SPDX-License-Identifier: MIT
import Foundation

/// A source-anchored, half-open PCM span. Both clocks are represented as
/// exact native frame indexes, not floating timestamps. This deliberately
/// supports varispeed only; preserving pitch requires a different DSP stage.
/// A source interval which cannot be represented on its native sample grid
/// is rejected rather than silently rounded.
public struct DeterministicPCMSpan: Equatable, Sendable {
    public static let outputRate = 48_000
    public static let maximumOutputFrames: Int64 = 48_000 * 3_600
    public let source: Range<Int64>
    public let sourceSupport: Range<Int64>
    public let timeline: Range<Int64>
    public let sampleRate: Int
    public let channels: Int
    public let gain: Float

    public init?(source: Range<Int64>, sourceSupport: Range<Int64>, timeline: Range<Int64>,
                 sampleRate: Int, channels: Int, gain: Float = 1) {
        guard (8_000...192_000).contains(sampleRate), (1...2).contains(channels),
              sourceSupport.lowerBound >= 0, sourceSupport.upperBound <= Int64(sampleRate) * 28_800,
              sourceSupport.lowerBound <= source.lowerBound, source.upperBound <= sourceSupport.upperBound,
              !source.isEmpty, timeline.lowerBound >= 0, !timeline.isEmpty,
              timeline.upperBound <= Self.maximumOutputFrames, gain.isFinite, (0...1).contains(gain)
        else { return nil }
        let sourceCount = source.upperBound - source.lowerBound
        let targetCount = timeline.upperBound - timeline.lowerBound
        // Existing editor speed bounds, relative to physical sample rates.
        let a = sourceCount * Int64(Self.outputRate), b = targetCount * Int64(sampleRate)
        guard a * 4 >= b, a <= b * 4 else { return nil }
        self.source = source; self.sourceSupport = sourceSupport; self.timeline = timeline
        self.sampleRate = sampleRate; self.channels = channels; self.gain = gain
    }

    /// Convert already-authored project intervals; exact source frame
    /// boundaries are required. The output grid has 80 frames per 600Hz tick.
    public static func frames(ticks: Range<Int64>, sampleRate: Int) -> Range<Int64>? {
        guard ticks.lowerBound >= 0, !ticks.isEmpty,
              (8_000...192_000).contains(sampleRate), ticks.upperBound <= 600 * 28_800 else { return nil }
        let a = ticks.lowerBound * Int64(sampleRate), b = ticks.upperBound * Int64(sampleRate)
        guard a.isMultiple(of: Int64(Project.timescale)), b.isMultiple(of: Int64(Project.timescale)) else { return nil }
        return (a / Int64(Project.timescale))..<(b / Int64(Project.timescale))
    }

    /// Exact integer quotient/remainder from a common origin, independent
    /// of chunk size. A source sample is not an inclusive end boundary.
    public func position(at outputFrame: Int64) -> (whole: Int64, fraction: Double)? {
        guard timeline.contains(outputFrame) else { return nil }
        let elapsed = UInt64(outputFrame - timeline.lowerBound)
        let count = UInt64(source.upperBound - source.lowerBound)
        let duration = UInt64(timeline.upperBound - timeline.lowerBound)
        let divided = duration.dividingFullWidth(elapsed.multipliedFullWidth(by: count))
        return (source.lowerBound + Int64(divided.quotient), Double(divided.remainder) / Double(duration))
    }
}

/// A bounded local PCM renderer, not yet connected to the native exporter.
/// It operates on one immutable source span at a time, independent of AVAssetReader
/// time-stretch state. Read calls must return the entire requested interleaved
/// range in source order. No omission is substituted with silence.
public struct DeterministicPCMRenderer: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case invalidWindow, incompleteSource, invalidSample
    }
    public static let maximumChunkFrames = 4096
    // A compact polyphase table: 64 taps, 257 fractional phases.
    // Linear interpolation between phases avoids a per-sample trig loop.
    private static let radius = 32
    private static let phases = 256
    public let span: DeterministicPCMSpan
    private let coefficients: [Double]
    /// Conservative full-scale output headroom of this *actual* filter.
    /// Each interpolated phase is a convex combination of two normalized
    /// coefficient rows, so its absolute sum cannot exceed the largest row.
    /// No source sample above unity is admitted by the native renderer.
    public let maximumOutputMagnitude: Float

    public init(span: DeterministicPCMSpan) {
        self.span = span
        let ratio = Double(span.source.count) / Double(span.timeline.count)
        // The unity path bypasses all filtering and remains sample-exact.
        guard ratio != 1 else {
            coefficients = []
            maximumOutputMagnitude = span.gain
            return
        }
        let cutoff = min(1, 1 / ratio) * 0.94
        var table = [Double]()
        table.reserveCapacity((Self.phases + 1) * Self.radius * 2)
        var absoluteBound = 0.0
        for phase in 0...Self.phases {
            let frac = Double(phase) / Double(Self.phases)
            var row: [Double] = []
            row.reserveCapacity(Self.radius * 2)
            for offset in (-Self.radius + 1)...Self.radius {
                let x = Double(offset) - frac
                let t = x * cutoff
                let sinc = abs(t) < 1e-12 ? 1 : sin(.pi * t) / (.pi * t)
                // Hann support taper; total DC response normalized per phase.
                let window = abs(x) < Double(Self.radius) ? 0.5 + 0.5 * cos(.pi * x / Double(Self.radius)) : 0
                row.append(cutoff * sinc * window)
            }
            let sum = row.reduce(0, +)
            let normalized = row.map { $0 / sum }
            absoluteBound = max(absoluteBound, normalized.reduce(0) { $0 + abs($1) })
            table.append(contentsOf: normalized)
        }
        coefficients = table
        // Round outward to include the final Float conversion; the source
        // convolution itself accumulates in Double.
        maximumOutputMagnitude = Float(absoluteBound * Double(span.gain)).nextUp
    }

    /// Returns stereo interleaved PCM; mono is duplicated explicitly.
    /// Outside the *authored support* of a clip, the convolution boundary is
    /// zero extension, not a missing-source fallback. No sample is read from
    /// outside the authored support. An absent in-support sample is fatal.
    public func render(_ range: Range<Int64>,
                       read: (Range<Int64>) throws -> [Float]) throws -> [Float] {
        guard !range.isEmpty,
              range.lowerBound >= span.timeline.lowerBound, range.upperBound <= span.timeline.upperBound,
              range.count <= Self.maximumChunkFrames,
              let first = span.position(at: range.lowerBound), let last = span.position(at: range.upperBound - 1)
        else { throw Failure.invalidWindow }
        let radius = coefficients.isEmpty ? 0 : Int64(Self.radius)
        let low = max(span.sourceSupport.lowerBound, first.whole - radius)
        let high = min(span.sourceSupport.upperBound, last.whole + radius + 1)
        guard low < high, high - low <= Int64(Self.maximumChunkFrames * 16 + Self.radius * 2 + 1)
        else { throw Failure.invalidWindow }
        let source = try read(low..<high)
        guard source.count == Int(high - low) * span.channels else { throw Failure.incompleteSource }
        guard source.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw Failure.invalidSample }
        var result = [Float](repeating: 0, count: range.count * 2)
        func value(_ frame: Int64, _ channel: Int) -> Double {
            guard frame >= low, frame < high else { return 0 }
            return Double(source[Int(frame - low) * span.channels + min(channel, span.channels - 1)])
        }
        for (index, frame) in range.enumerated() {
            guard let p = span.position(at: frame) else { throw Failure.invalidWindow }
            if coefficients.isEmpty {
                result[index * 2] = Float(value(p.whole, 0)) * span.gain
                result[index * 2 + 1] = Float(value(p.whole, 1)) * span.gain
                continue
            }
            let phase = p.fraction * Double(Self.phases)
            let phaseLow = min(Self.phases - 1, Int(phase))
            let alpha = phase - Double(phaseLow)
            let offset = phaseLow * Self.radius * 2
            var l = 0.0, r = 0.0
            for tap in 0..<(Self.radius * 2) {
                let c = coefficients[offset + tap] * (1 - alpha)
                    + coefficients[offset + Self.radius * 2 + tap] * alpha
                let position = p.whole + Int64(tap - Self.radius + 1)
                l += c * value(position, 0); r += c * value(position, 1)
            }
            // Do not clip individual voices. A mixer can sum them before the
            // final encoder saturation. Bandlimited resampling may overshoot.
            result[index * 2] = Float(l * Double(span.gain))
            result[index * 2 + 1] = Float(r * Double(span.gain))
        }
        return result
    }
}

/// Render one timeline window from a stable lane order. Gaps arise only
/// where no authored span intersects the window; voiced source I/O failures
/// propagate. This core is intentionally format agnostic and does no encoding.
public enum DeterministicPCMMix {
    public static func render(_ window: Range<Int64>, lanes: [DeterministicPCMRenderer],
                              read: (Int, Range<Int64>) throws -> [Float]) throws -> [Float] {
        guard window.lowerBound >= 0, !window.isEmpty,
              window.upperBound <= DeterministicPCMSpan.maximumOutputFrames,
              window.count <= DeterministicPCMRenderer.maximumChunkFrames, lanes.count <= 64
        else { throw DeterministicPCMRenderer.Failure.invalidWindow }
        var mixed = [Double](repeating: 0, count: window.count * 2)
        for (lane, renderer) in lanes.enumerated() {
            let low = max(window.lowerBound, renderer.span.timeline.lowerBound)
            let high = min(window.upperBound, renderer.span.timeline.upperBound)
            if low >= high { continue }
            let samples = try renderer.render(low..<high) { try read(lane, $0) }
            let offset = Int(low - window.lowerBound) * 2
            for i in samples.indices { mixed[offset + i] += Double(samples[i]) }
        }
        return mixed.map { Float(max(-1, min(1, $0))) }
    }
}
