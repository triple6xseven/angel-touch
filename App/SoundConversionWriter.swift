// SPDX-License-Identifier: MIT
import Foundation
import Darwin
@preconcurrency import AVFoundation
import AudioToolbox
import CryptoKit
import EditingCore

/// Integer targets are explicitly quantized so the decoded result can be
/// checked against that exact grid, including channel order and the tail.
final class SoundConversionWriter {
    private typealias Format = SoundConversionPlan.Format
    private typealias Issue = SoundConversionPlan.Issue

    private let file: AVAudioFile
    private let buffer: AVAudioPCMBuffer
    private let format: Format
    private let channels: Int
    private let scratch: URL
    private let identity: stat
    private var reference: [Float]
    private var digest = SHA256()

    static func plan(for stream: SoundConversionStream, sourceBytes: Int64) throws -> SoundConversionPlan {
        let rate = stream.sampleRate
        let channels = stream.channels
        var supported: Set<Format> = [.wavFloat32, .wav16]
        // A codec-wide list includes rates for other channel counts. Probe
        // the actual native input shape and the selected AAC strategy.
        if let converter = probe(.aac128, rate: rate, channels: channels) {
            converter.bitRateStrategy = AVAudioBitRateStrategy_Constant
            let applicable = Set(converter.applicableEncodeBitRates?.map(\.intValue) ?? [])
            for choice in Format.allCases {
                guard let kbps = choice.kbps, applicable.contains(kbps * 1_000) else { continue }
                converter.bitRate = kbps * 1_000
                if converter.bitRate == kbps * 1_000 { supported.insert(choice) }
            }
        }
        for choice in [Format.alac16, .alac24] {
            if probe(choice, rate: rate, channels: channels) != nil { supported.insert(choice) }
        }
        return try SoundConversionPlan(sampleRate: rate, channels: channels, frames: stream.frames,
                                       sourceBytes: sourceBytes, supported: supported)
    }

    private static func probe(_ format: Format, rate: Int, channels: Int) -> AVAudioConverter? {
        var settings = Self.settings(for: format, rate: rate, channels: channels)
        settings.removeValue(forKey: AVEncoderBitRateKey)
        guard let input = AVAudioFormat(commonFormat: client(format), sampleRate: Double(rate),
                                        channels: UInt32(channels), interleaved: true),
              let output = AVAudioFormat(settings: settings),
              output.sampleRate == input.sampleRate, output.channelCount == input.channelCount
        else { return nil }
        return AVAudioConverter(from: input, to: output)
    }

    private static func client(_ format: Format) -> AVAudioCommonFormat {
        switch format {
        case .wav16, .alac16: .pcmFormatInt16
        case .alac24: .pcmFormatInt32
        default: .pcmFormatFloat32
        }
    }

    private static func settings(for format: Format, rate: Int, channels: Int) -> [String: Any] {
        var settings: [String: Any] = [AVSampleRateKey: Double(rate), AVNumberOfChannelsKey: channels]
        if let kbps = format.kbps {
            settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            settings[AVEncoderBitRateStrategyKey] = AVAudioBitRateStrategy_Constant
            settings[AVEncoderBitRateKey] = kbps * 1_000
        } else if format == .alac16 || format == .alac24 {
            settings[AVFormatIDKey] = kAudioFormatAppleLossless
            settings[AVEncoderBitDepthHintKey] = format == .alac16 ? 16 : 24
        } else {
            settings[AVFormatIDKey] = kAudioFormatLinearPCM
            settings[AVLinearPCMIsFloatKey] = format == .wavFloat32
            settings[AVLinearPCMBitDepthKey] = format == .wavFloat32 ? 32 : 16
            settings[AVLinearPCMIsNonInterleaved] = false
            settings[AVLinearPCMIsBigEndianKey] = false
        }
        return settings
    }

    init(scratch: URL, plan: SoundConversionPlan, format: SoundConversionPlan.Format) throws {
        try plan.check(format)
        var old = stat()
        guard Darwin.lstat(scratch.path, &old) != 0, errno == ENOENT else { throw Issue.writeFailed }
        let settings = Self.settings(for: format, rate: plan.sampleRate, channels: plan.channels)
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: scratch, settings: settings,
                                   commonFormat: Self.client(format), interleaved: true)
        } catch { throw Issue.writeFailed }
        var initial = stat()
        let processing = file.processingFormat
        guard Darwin.lstat(scratch.path, &initial) == 0, SoundShelfStorage.regular(initial),
              processing.sampleRate == Double(plan.sampleRate), processing.channelCount == UInt32(plan.channels),
              processing.commonFormat == Self.client(format), processing.isInterleaved || plan.channels == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: processing, frameCapacity: 16_384)
        else { file.close(); throw Issue.unsupported }
        self.scratch = scratch
        self.file = file
        self.buffer = buffer
        self.format = format
        channels = plan.channels
        identity = initial
        reference = [Float](repeating: 0, count: 16_384 * plan.channels)
    }

    func append(_ samples: UnsafeBufferPointer<Float>) throws {
        try Task.checkCancellation()
        guard !samples.isEmpty, samples.count <= reference.count, samples.count.isMultiple(of: channels),
              let source = samples.baseAddress else { throw Issue.verification }
        buffer.frameLength = AVAudioFrameCount(samples.count / channels)
        let list = buffer.mutableAudioBufferList.pointee
        let sampleBytes = format == .wav16 || format == .alac16 ? 2 : 4
        guard list.mNumberBuffers == 1, list.mBuffers.mNumberChannels == UInt32(channels),
              Int(list.mBuffers.mDataByteSize) >= samples.count * sampleBytes,
              let data = list.mBuffers.mData else { throw Issue.verification }
        if let depth = format.bitDepth, depth == 16 || depth == 24 {
            let divisor = Float(Int32(1) << (depth - 1))
            for i in samples.indices {
                let value = try SoundConversionPlan.integerSample(samples[i], bitDepth: depth)
                if depth == 16 {
                    data.assumingMemoryBound(to: Int16.self)[i] = Int16(value)
                } else {
                    // In a 32-bit PCM client, 24-bit values occupy the high bits.
                    data.assumingMemoryBound(to: Int32.self)[i] = value << 8
                }
                reference[i] = Float(value) / divisor
            }
            reference.withUnsafeBufferPointer { pcm in
                digest.update(bufferPointer: UnsafeRawBufferPointer(start: pcm.baseAddress, count: samples.count * 4))
            }
        } else {
            data.copyMemory(from: source, byteCount: samples.count * 4)
            if format == .wavFloat32 { digest.update(bufferPointer: UnsafeRawBufferPointer(samples)) }
        }
        do { try file.write(from: buffer) } catch { throw Issue.writeFailed }
        try checkSize()
    }

    private func checkSize() throws {
        var info = stat()
        guard Darwin.lstat(scratch.path, &info) == 0, SoundShelfStorage.regular(info),
              info.st_dev == identity.st_dev, info.st_ino == identity.st_ino else { throw Issue.writeFailed }
        guard info.st_size <= SoundConversionPlan.maximumFileBytes else { throw Issue.tooLarge }
    }

    func finish() throws -> SHA256.Digest? {
        file.close()
        try checkSize()
        return format.kbps == nil ? digest.finalize() : nil
    }

    /// Check the reopened file, including the actual codec and encoded depth.
    /// ALAC source-depth flags 1 and 3 denote 16-bit and 24-bit PCM.
    static func checkEncoding(_ stream: AudioStreamBasicDescription, format: SoundConversionPlan.Format) throws {
        switch format {
        case .wavFloat32, .wav16:
            let floating = format == .wavFloat32
            let flag = floating ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger
            guard stream.mFormatID == kAudioFormatLinearPCM, stream.mFormatFlags & flag != 0,
                  stream.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  stream.mBitsPerChannel == (floating ? 32 : 16) else { throw Issue.verification }
        case .alac16, .alac24:
            guard stream.mFormatID == kAudioFormatAppleLossless,
                  stream.mFormatFlags == (format == .alac16 ? 1 : 3) else { throw Issue.verification }
        default:
            guard stream.mFormatID == kAudioFormatMPEG4AAC,
                  stream.mFormatFlags == 0 || stream.mFormatFlags == 2 else { throw Issue.verification }
        }
    }
}
