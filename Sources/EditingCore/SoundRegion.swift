// SPDX-License-Identifier: MIT
import Foundation

/// A one-off edit of an immutable library recording. All positions are native
/// sample frames, independent of both channel count and the project clock.
public struct SoundRegion: Equatable, Sendable {
    public enum Mode: String, Sendable, CaseIterable { case keep, cut, mute }
    public enum Issue: Error, Equatable, Sendable { case selection, fade, time, invalidBuffer }

    private static let rates = 8_000...192_000
    private static let maxSeconds: Int64 = 7 * 86_400
    private static let decimalScale: Int64 = 10_000_000

    public let frames: Int64
    public let selection: Range<Int64>
    public let mode: Mode
    public let fadeIn: Int64
    public let fadeOut: Int64
    public let outputFrames: Int64

    /// The caller validates the recording duration at its own sample rate.
    /// The upper bound here also makes endpoint and fade arithmetic safe.
    public init(frames: Int64, selection: Range<Int64>, mode: Mode,
                fadeIn: Int64 = 0, fadeOut: Int64 = 0) throws {
        guard frames > 0, frames <= Int64(Self.rates.upperBound) * Self.maxSeconds,
              selection.lowerBound >= 0, selection.upperBound <= frames,
              selection.lowerBound < selection.upperBound else { throw Issue.selection }
        let length = selection.upperBound - selection.lowerBound
        let count: Int64 = switch mode {
        case .keep: length
        case .cut: frames - length
        case .mute: frames
        }
        guard count > 0 else { throw Issue.selection }
        guard fadeIn >= 0, fadeIn <= count, fadeOut >= 0, fadeOut <= count - fadeIn
        else { throw Issue.fade }
        self.frames = frames
        self.selection = selection
        self.mode = mode
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        outputFrames = count
    }

    /// Parse up to seven decimal places with exact integer arithmetic.
    /// Round toward the later frame at a tie. Reject out-of-range times
    /// before rounding, even a fraction of a frame over the duration limit.
    public static func frame(seconds: String, rate: Int) throws -> Int64 {
        guard rates.contains(rate), seconds.utf8.prefix(65).count <= 64 else { throw Issue.time }
        let parts = seconds.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard (1...2).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let whole = Int64(parts[0]), whole <= maxSeconds else { throw Issue.time }
        let base = whole * Int64(rate)
        guard parts.count == 2 else { return base }
        guard parts[1].utf8.count <= 7, let fraction = Int64(parts[1]),
              whole < maxSeconds || fraction == 0 else { throw Issue.time }
        let scale = parts[1].utf8.reduce(Int64(1)) { value, _ in value * 10 }
        return base + (fraction * Int64(rate) + scale / 2) / scale
    }

    /// Round trips even at 192 kHz. Invalid arguments produce an empty
    /// editor field, never an apparent zero-second boundary.
    public static func seconds(_ frame: Int64, rate: Int) -> String {
        guard rates.contains(rate), frame >= 0, frame <= maxSeconds * Int64(rate) else { return "" }
        let divisor = Int64(rate)
        let whole = String(frame / divisor)
        let fraction = ((frame % divisor) * decimalScale + divisor / 2) / divisor
        guard fraction != 0 else { return whole }
        var digits = String(decimalScale + fraction).dropFirst()
        while digits.last == "0" { digits.removeLast() }
        return whole + "." + String(digits)
    }

    /// Supply consecutive, interleaved chunks of 1...16,384 frames, giving
    /// the first source frame of each. The sink must consume its pointer
    /// synchronously. An excluded chunk makes no callback. A chunk crossing
    /// an edit may emit multiple runs, always in output order.
    public func process(_ pcm: UnsafeBufferPointer<Float>, sourceStart: Int64, channels: Int,
                        emit: (UnsafeBufferPointer<Float>) throws -> Void) throws {
        try Task.checkCancellation()
        guard (1...2).contains(channels), !pcm.isEmpty, pcm.count <= 16_384 * channels,
              pcm.count.isMultiple(of: channels), sourceStart >= 0, sourceStart < frames
        else { throw Issue.invalidBuffer }
        let count = Int64(pcm.count / channels)
        guard count <= frames - sourceStart, pcm.allSatisfy(\.isFinite) else { throw Issue.invalidBuffer }
        let chunk = sourceStart..<(sourceStart + count)

        // Intersect before indexing. An unmodified run borrows the decoder's
        // samples directly. A fade or mute allocates at most one chunk.
        func send(_ span: Range<Int64>, shift: Int64 = 0, muted: Bool = false) throws {
            let run = span.clamped(to: chunk)
            guard !run.isEmpty else { return }
            try Task.checkCancellation()
            let first = Int(run.lowerBound - sourceStart) * channels
            let end = Int(run.upperBound - sourceStart) * channels
            let start = run.lowerBound - shift
            if !muted && start >= fadeIn && run.upperBound - shift <= outputFrames - fadeOut {
                try emit(UnsafeBufferPointer(rebasing: pcm[first..<end]))
                return
            }
            var output = [Float](repeating: 0, count: end - first)
            if !muted {
                // Both outermost samples reach zero for a nonzero fade.
                // Two or more fade frames include the unity endpoint.
                for local in 0..<run.count {
                    let position = start + Int64(local)
                    let gain: Float
                    if position < fadeIn {
                        gain = Float(Double(position) / Double(max(1, fadeIn - 1)))
                    } else if position >= outputFrames - fadeOut {
                        gain = Float(Double(outputFrames - 1 - position) / Double(max(1, fadeOut - 1)))
                    } else {
                        gain = 1
                    }
                    for channel in 0..<channels {
                        let index = local * channels + channel
                        output[index] = pcm[first + index] * gain
                    }
                }
            }
            try Task.checkCancellation()
            try output.withUnsafeBufferPointer(emit)
        }

        switch mode {
        case .keep:
            try send(selection, shift: selection.lowerBound)
        case .cut:
            try send(0..<selection.lowerBound)
            try send(selection.upperBound..<frames, shift: selection.upperBound - selection.lowerBound)
        case .mute:
            try send(0..<selection.lowerBound)
            try send(selection, muted: true)
            try send(selection.upperBound..<frames)
        }
    }
}
