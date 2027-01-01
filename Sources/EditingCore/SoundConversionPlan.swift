// SPDX-License-Identifier: MIT
import Foundation

/// A full local recording on its native sample clock. An encoder may offer
/// fewer formats for this rate and channel count than it offers in general.
public struct SoundConversionPlan: Equatable, Sendable {
    public enum Issue: Error, Equatable, Sendable {
        case invalidSource, unsupported, tooLarge, writeFailed, verification, busy
    }

    public enum Format: String, CaseIterable, Hashable, Sendable {
        case wavFloat32, wav16, alac16, alac24
        case aac96, aac128, aac160, aac192, aac256

        public var fileExtension: String {
            switch self {
            case .wavFloat32, .wav16: "wav"
            default: "m4a"
            }
        }

        public var bitDepth: Int? {
            switch self {
            case .wavFloat32: 32
            case .wav16, .alac16: 16
            case .alac24: 24
            default: nil
            }
        }

        /// Total requested stream rate. It does not double for stereo.
        public var kbps: Int? {
            switch self {
            case .aac96: 96
            case .aac128: 128
            case .aac160: 160
            case .aac192: 192
            case .aac256: 256
            default: nil
            }
        }
    }

    public struct Output: Equatable, Sendable {
        public let format: Format
        public let bytes: Int64
        public let sampleRate: Int
        public let channels: Int
        public let frames: Int64
        /// AAC payload rate across all packets, excluding the M4A container.
        public let measuredKbps: Double?
        public let levels: SoundSignal.Comparison?
        public var duration: Double { Double(frames) / Double(sampleRate) }
    }

    public struct AACPackets: Equatable, Sendable {
        private let validFrames: Int64
        private let priming: Int32
        private let remainder: Int32
        private let framesPerPacket: UInt32
        private let count: UInt64
        private let bytes: UInt64

        public init(validFrames: Int64, priming: Int32, remainder: Int32, framesPerPacket: UInt32,
                    count: UInt64, bytes: UInt64) {
            self.validFrames = validFrames
            self.priming = priming
            self.remainder = remainder
            self.framesPerPacket = framesPerPacket
            self.count = count
            self.bytes = bytes
        }

        fileprivate func measuredRate(plan: SoundConversionPlan, target: Int, fileBytes: Int64) throws -> Double {
            guard validFrames == plan.frames, priming >= 0, remainder >= 0, framesPerPacket == 1_024,
                  count > 0, bytes > 0, bytes < UInt64(fileBytes) else { throw Issue.verification }
            let total = validFrames + Int64(priming) + Int64(remainder)
            guard total.isMultiple(of: 1_024), UInt64(total / 1_024) == count else { throw Issue.verification }
            let rate = Double(bytes) * 8 * Double(plan.sampleRate) / Double(total) / 1_000
            // A short transient may use only a handful of packets. For
            // longer streams allow a packet's worth of reservoir and rounding
            // while rejecting a materially different CBR preset.
            if count >= 20 {
                let tolerance = 0.04 + 1 / Double(count)
                guard abs(rate / Double(target) - 1) <= tolerance else { throw Issue.verification }
            }
            return rate
        }
    }

    public static let maximumFileBytes = SoundShelf.maximumFileBytes
    public let sampleRate: Int
    public let channels: Int
    public let frames: Int64
    public let sourceBytes: Int64
    public let formats: [Format]
    public var duration: Double { Double(frames) / Double(sampleRate) }

    public init(sampleRate: Int, channels: Int, frames: Int64, sourceBytes: Int64,
                supported: Set<Format>) throws {
        guard sourceBytes > 0 else { throw Issue.invalidSource }
        guard sourceBytes <= Self.maximumFileBytes else { throw Issue.tooLarge }
        guard (8_000...192_000).contains(sampleRate), (1...2).contains(channels),
              frames > 0, frames <= Int64(sampleRate) * 7 * 86_400,
              !supported.isEmpty else { throw Issue.unsupported }
        self.sampleRate = sampleRate
        self.channels = channels
        self.frames = frames
        self.sourceBytes = sourceBytes
        formats = Format.allCases.filter { choice in
            supported.contains(choice) &&
            Self.estimate(choice, rate: sampleRate, channels: channels, frames: frames) <= Self.maximumFileBytes
        }
        guard !formats.isEmpty else { throw Issue.tooLarge }
    }

    /// WAV includes an allowance for page alignment. AAC includes a small
    /// container and sample-table estimate. ALAC reports the corresponding
    /// uncompressed PCM size only. Actual compression depends on the samples.
    public func estimatedBytes(for format: Format) -> Int64 {
        Self.estimate(format, rate: sampleRate, channels: channels, frames: frames)
    }

    public func estimatedSavingsPercent(for format: Format) -> Double {
        100 * (1 - Double(estimatedBytes(for: format)) / Double(sourceBytes))
    }

    private static func estimate(_ format: Format, rate: Int, channels: Int, frames: Int64) -> Int64 {
        // The largest permitted input has 116,121,600,000 frames. All
        // products below stay within Int64 even before dividing by rate.
        if let kbps = format.kbps {
            let denominator = Int64(rate) * 8
            let audio = (frames * Int64(kbps * 1_000) + denominator - 1) / denominator
            let table = ((frames + 1_023) / 1_024) * 4
            return audio + table + 4_096
        }
        let samples = frames * Int64(channels)
        switch format {
        case .wavFloat32: return samples * 4 + 4_096
        case .wav16: return samples * 2 + 4_096
        case .alac24: return samples * 3
        case .alac16: return samples * 2
        default: return Int64.max
        }
    }

    public func check(_ format: Format) throws {
        guard estimatedBytes(for: format) <= Self.maximumFileBytes else { throw Issue.tooLarge }
        guard formats.contains(format) else { throw Issue.unsupported }
    }

    /// Admission uses an estimate. Publication always uses actual file bytes,
    /// decoder properties and a count of the complete presented frame stream.
    public func output(format: Format, sampleRate: Int, channels: Int,
                       frames: Int64, bytes: Int64, aac: AACPackets? = nil,
                       levels: SoundSignal.Comparison? = nil) throws -> Output {
        try check(format)
        guard bytes <= Self.maximumFileBytes else { throw Issue.tooLarge }
        guard bytes > 0, sampleRate == self.sampleRate, channels == self.channels, frames == self.frames
        else { throw Issue.verification }
        if format == .wav16 || format == .wavFloat32 {
            let minimum = frames * Int64(channels) * (format == .wav16 ? 2 : 4) + 44
            guard bytes >= minimum else { throw Issue.verification }
        }
        let measured: Double?
        if let target = format.kbps {
            guard let aac else { throw Issue.verification }
            measured = try aac.measuredRate(plan: self, target: target, fileBytes: bytes)
        } else {
            guard aac == nil else { throw Issue.verification }
            measured = nil
        }
        if let levels, levels.input.samples != frames * Int64(channels) { throw Issue.verification }
        return Output(format: format, bytes: bytes, sampleRate: sampleRate, channels: channels,
                      frames: frames, measuredKbps: measured, levels: levels)
    }

    /// Output timestamps already account for decoder delay. Trim attachments
    /// identify where those presented frames begin in the raw sample buffer.
    /// Drop only boundary priming/padding, never a hole in the recording.
    public func window(outputStart: Double, rawFrames: Int, trimStart: Int, trimEnd: Int,
                       written: Int64) throws -> Range<Int> {
        guard (1...1_048_576).contains(rawFrames), trimStart >= 0, trimStart <= rawFrames,
              trimEnd >= 0, trimEnd <= rawFrames - trimStart, written >= 0, written <= frames
        else { throw Issue.verification }
        let count = rawFrames - trimStart - trimEnd
        if count == 0 { return 0..<0 }
        guard outputStart.isFinite, outputStart >= -Double(rawFrames),
              outputStart <= Double(frames + Int64(rawFrames)) else { throw Issue.verification }
        let offset = Int64(outputStart.rounded())
        let lower = max(0, -offset)
        let upper = min(Int64(count), frames - offset)
        guard lower < upper else { return 0..<0 }
        guard offset + lower == written, abs(outputStart + Double(lower) - Double(written)) < 0.5
        else { throw Issue.verification }
        return (trimStart + Int(lower))..<(trimStart + Int(upper))
    }

    /// Convert explicitly to the requested signed PCM grid. Float masters
    /// beyond full scale must stay float unless deliberately edited first.
    public static func integerSample(_ value: Float, bitDepth: Int) throws -> Int32 {
        guard bitDepth == 16 || bitDepth == 24, value.isFinite, value >= -1, value <= 1
        else { throw Issue.unsupported }
        let scale: Int32 = 1 << (bitDepth - 1)
        return min(scale - 1, Int32((value * Float(scale)).rounded(.toNearestOrEven)))
    }
}
