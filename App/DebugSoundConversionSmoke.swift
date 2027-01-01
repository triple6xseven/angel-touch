// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CryptoKit
@preconcurrency import AVFoundation
import EditingCore

/// Disposable one-second probes. No access to the user's shelf or projects.
enum DebugSoundConversionSmoke {
    private typealias Format = SoundConversionPlan.Format
    private struct Failure: LocalizedError {
        let detail: String
        init(_ detail: String) { self.detail = detail }
        var errorDescription: String? { detail }
    }

    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Double] = []

        func record(_ value: Double) {
            lock.lock()
            defer { lock.unlock() }
            values.append(value)
        }

        func verify(completed: Bool) throws {
            lock.lock()
            defer { lock.unlock() }
            guard values.first == 0, let last = values.last, values.allSatisfy({ (0...1).contains($0) }),
                  values == values.sorted(), (completed ? last == 1 : last > 0 && last < 1)
            else { throw Failure("Invalid progress \(values), expected completion \(completed).") }
        }
    }

    struct Probe {
        let rate: Int
        let channels: Int
        let floating: Bool
        var radius: Int { rate / 25 }
        var name: String { "\(rate) Hz, \(channels) ch" }

        func center(_ channel: Int, _ pulse: Int) -> Int {
            let first = channel == 0 ? 12 : 37
            let second = channels == 1 || channel == 1 ? 88 : 63
            return rate * (pulse == 0 ? first : second) / 100
        }

        func peak(_ channel: Int, _ pulse: Int) -> Double {
            channel == 0 ? (pulse == 0 ? 0.62 : 0.24) : (pulse == 0 ? 0.32 : 0.48)
        }

        /// A single diagnostic frequency, Hann-windowed twice per channel.
        /// Distinct times and levels expose channel swaps, downmixing and gaps.
        func generate(at url: URL) throws -> [Float] {
            // The float probe carries actual 24-bit values. A 16-bit intermediate
            // cannot pass its ALAC24 and float round trips by relabeling the file.
            let scale = floating ? 8_388_608.0 : 32_768.0
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate),
                AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: floating ? 32 : 16,
                AVLinearPCMIsFloatKey: floating, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let file = try AVAudioFile(forWriting: url, settings: settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            defer { file.close() }
            guard file.processingFormat.channelCount == UInt32(channels), !file.processingFormat.isInterleaved,
                  let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(rate)),
                  let samples = buffer.floatChannelData else { throw Failure("No PCM generator buffer.") }
            buffer.frameLength = UInt32(rate)
            var reference = [Float](repeating: 0, count: channels * rate)
            for channel in 0..<channels {
                for pulse in 0..<2 {
                    let middle = center(channel, pulse)
                    let gain = peak(channel, pulse)
                    for offset in -radius..<radius {
                        let envelope = 0.5 + 0.5 * cos(Double.pi * Double(offset) / Double(radius))
                        let wave = sin(2_000 * Double.pi * Double(offset) / Double(rate))
                        let sample = (gain * envelope * wave * scale).rounded() / scale
                        reference[(middle + offset) * channels + channel] = Float(sample)
                    }
                }
                for frame in 0..<rate { samples[channel][frame] = reference[frame * channels + channel] }
            }
            try file.write(from: buffer)
            return reference
        }
    }

    @MainActor
    static func run() async throws -> String {
        try await exercise()
    }

    private static func exercise() async throws -> String {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("Angel-Conversion-Check-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let store = SoundShelfStore(root: scratch.appendingPathComponent("Library", isDirectory: true))
        var wave = 0, aac = 0, alac = 0
        var encoderReports = [String]()
        var bytes: Int64 = 0
        var step = "setup"
        do {
            for probe in [Probe(rate: 48_000, channels: 2, floating: false),
                          Probe(rate: 44_100, channels: 1, floating: true)] {
                try Task.checkCancellation()
                step = "\(probe.name) WAV generation and shelf import"
                let original = scratch.appendingPathComponent("Pulse-\(probe.rate).wav")
                let reference = try probe.generate(at: original)
                let digest = try hash(original)
                let item = try await store.add(original)
                let source = try await store.url(for: item)
                guard source != original, item.digest == digest, try hash(source) == digest
                else { throw Failure("Shelf import lost the original SHA-256.") }

                step = "\(probe.name) inspection"
                let plan = try await SoundConversionEngine.inspect(item: item, source: source)
                guard plan.channels == probe.channels, plan.sampleRate == probe.rate,
                      plan.frames == Int64(probe.rate), abs(plan.duration - 1) <= 1 / Double(probe.rate),
                      plan.sourceBytes == item.bytes, plan.formats.contains(.wav16), plan.formats.contains(.wavFloat32),
                      Set(plan.formats).count == plan.formats.count else {
                    throw Failure("Plan \(plan.sampleRate) Hz, \(plan.channels) ch, \(plan.frames) frames, " +
                                  "\(plan.duration) s, \(plan.sourceBytes) bytes, \(plan.formats).")
                }
                let aacBefore = aac, alacBefore = alac
                for format in plan.formats {
                    try Task.checkCancellation()
                    let owner = try AudioShareDirectory()
                    let destination = owner.url.appendingPathComponent("Pulse." + format.fileExtension)
                    defer { owner.discardUnpublished(destination) }
                    step = "\(probe.name) \(format.rawValue) encode"
                    let meter = Meter()
                    let result = try await SoundConversionEngine.write(item: item, source: source, format: format,
                                                                       destination: destination) { meter.record($0) }
                    try meter.verify(completed: true)
                    step = "\(probe.name) \(format.rawValue) output checks"
                    let info = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    let size = info.fileSize ?? -1
                    guard owner.matches, info.isRegularFile == true, info.isSymbolicLink != true,
                          result.format == format, size > 0, result.bytes == Int64(size),
                          result.channels == probe.channels, result.sampleRate == probe.rate,
                          result.frames == plan.frames, result.duration == plan.duration,
                          let levels = result.levels, levels.input.samples == plan.frames * Int64(plan.channels),
                          levels.input.peakDB != nil, levels.output.rmsDB != nil,
                          (format.kbps != nil) == (result.measuredKbps != nil) else {
                        throw Failure("Got \(result.format), \(result.bytes)/\(size) bytes, \(result.channels) ch, " +
                                      "\(result.sampleRate) Hz, \(result.frames) frames, \(result.duration) s.")
                    }
                    step = "\(probe.name) \(format.rawValue) readback"
                    let samples = try await decode(destination, format: format, probe: probe)
                    try check(samples, reference: reference, probe: probe, format: format)
                    guard try hash(source) == digest, try hash(original) == digest
                    else { throw Failure("Source SHA-256 changed after encoding.") }
                    if format.kbps != nil { aac += 1 }
                    else if format == .wav16 || format == .wavFloat32 { wave += 1 }
                    else { alac += 1 }
                    bytes += result.bytes
                }
                // The device may not expose every codec at both rates.
                // Count only profiles independently decoded and checked.
                for (name, count) in [("AAC", aac - aacBefore), ("ALAC", alac - alacBefore)] {
                    let result = count > 0 ? "\(count) verified" : "unavailable, not tested"
                    encoderReports.append("\(probe.rate) Hz \(name) \(result)")
                }
                step = "\(probe.name) negative controls"
                try await negativeControls(item, source: source)
                guard try await store.url(for: item) == source, try hash(source) == digest, try hash(original) == digest
                else { throw Failure("A rejected operation changed the source.") }
            }
            try Task.checkCancellation()
            return "Conversion verified · WAV \(wave) · AAC \(aac) · ALAC \(alac) · \(bytes) bytes · " +
                "48 kHz stereo · 44.1 kHz mono · pulse timing and RMS · SHA-256 unchanged · cancellation and refusals · " +
                encoderReports.joined(separator: " · ")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let detail = (error as? Failure)?.detail ?? String(describing: error)
            throw Failure("Conversion failed during \(step): \(detail)")
        }
    }

    private static func hash(_ url: URL) throws -> Data {
        Data(SHA256.hash(data: try Data(contentsOf: url)))
    }

    /// Read the presentation timeline through a fresh asset. AAC packets may
    /// contain priming and trailing samples outside their presented duration.
    private static func decode(_ url: URL, format: Format, probe: Probe) async throws -> [Float] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first,
              let description = try await track.load(.formatDescriptions).first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { throw Failure("Missing stream description or unexpected track count \(tracks.count).") }
        let range = try await track.load(.timeRange)
        let seconds = range.duration.seconds
        let tolerance = format.kbps == nil ? 0 : 1_024
        let correctCodec: Bool
        switch format {
        case .wav16, .wavFloat32:
            correctCodec = stream.mFormatID == kAudioFormatLinearPCM &&
                stream.mBitsPerChannel == (format == .wav16 ? 16 : 32) &&
                (stream.mFormatFlags & kAudioFormatFlagIsFloat != 0) == (format == .wavFloat32)
        case .alac16, .alac24:
            correctCodec = stream.mFormatID == kAudioFormatAppleLossless &&
                stream.mFormatFlags == (format == .alac16 ? 1 : 3)
        default:
            correctCodec = stream.mFormatID == kAudioFormatMPEG4AAC
        }
        guard correctCodec, stream.mSampleRate == Double(probe.rate),
              stream.mChannelsPerFrame == UInt32(probe.channels),
              abs(seconds - 1) * Double(probe.rate) <= Double(tolerance) + 1 else {
            throw Failure("Stream id \(stream.mFormatID), flags \(stream.mFormatFlags), \(stream.mBitsPerChannel) bits, " +
                          "\(stream.mSampleRate) Hz, \(stream.mChannelsPerFrame) ch, \(seconds) s.")
        }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Failure("No Float32 readback.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Reader did not start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var pcm = [Float]()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(sample)
            if frames == 0 { continue }
            guard frames > 0, frames <= probe.rate + 4_096, CMSampleBufferDataIsReady(sample),
                  let block = CMSampleBufferGetDataBuffer(sample)
            else { throw Failure("Bad PCM block of \(frames) frames after \(pcm.count / probe.channels).") }
            // Count presented frames only. The start trim locates the first
            // valid frame within the raw PCM, the output stamp locates it in time.
            let rate = Double(probe.rate)
            let position = (CMSampleBufferGetOutputPresentationTimeStamp(sample) - range.start).seconds * rate
            let length = CMSampleBufferGetOutputDuration(sample).seconds * rate
            var trim = 0.0
            if let value = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart,
                                           attachmentModeOut: nil) as? NSDictionary {
                trim = CMTimeMakeFromDictionary(value as CFDictionary).seconds * rate
            }
            guard abs(position) < 2 * rate, length >= 0, trim >= 0, trim + length < Double(frames) + 0.5
            else { throw Failure("PCM at \(position), length \(length), trim \(trim), raw frames \(frames).") }
            let start = Int(position.rounded())
            let lower = max(0, start)
            let upper = min(Int((seconds * rate).rounded()), start + Int(length.rounded()))
            if upper <= lower { continue }
            let first = Int(trim.rounded()) + lower - start
            guard lower == pcm.count / probe.channels, first + upper - lower <= frames
            else { throw Failure("PCM range \(lower)..<\(upper) at \(pcm.count / probe.channels), offset \(first).") }
            let count = (upper - lower) * probe.channels
            let bytes = count * MemoryLayout<Float>.size
            let offset = first * probe.channels * MemoryLayout<Float>.size
            guard CMBlockBufferGetDataLength(block) >= offset + bytes else {
                throw Failure("PCM block \(CMBlockBufferGetDataLength(block)) bytes, need \(offset + bytes).")
            }
            var chunk = [Float](repeating: 0, count: count)
            let status = chunk.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: bytes, destination: address)
            }
            guard status == noErr else { throw Failure("PCM copy status \(status).") }
            pcm.append(contentsOf: chunk)
        }
        // EOF can arrive a little before the reader publishes its final state.
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        let frames = pcm.count / probe.channels
        guard reader.status == .completed, abs(frames - probe.rate) <= tolerance,
              frames == Int((seconds * Double(probe.rate)).rounded()) else {
            throw Failure("Read \(frames)/\(probe.rate) frames, status \(reader.status.rawValue), " +
                          "error \(String(describing: reader.error)).")
        }
        return pcm
    }

    private static func check(_ pcm: [Float], reference: [Float], probe: Probe, format: Format) throws {
        let frames = pcm.count / probe.channels
        let lossy = format.kbps != nil
        let precise = probe.floating && (format == .wavFloat32 || format == .alac24)
        let sampleTolerance = 3.0 / (precise ? 8_388_608.0 : 32_768.0)
        for channel in 0..<probe.channels {
            for pulse in 0..<2 {
                let start = pulse == 0 ? 0 : probe.rate / 2
                let end = pulse == 0 ? probe.rate / 2 : frames
                let center = probe.center(channel, pulse)
                var energy = 0.0, moment = 0.0, outside = 0.0
                let slack = lossy ? 2_048 : 1
                for frame in start..<end {
                    let index = frame * probe.channels + channel
                    let sample = Double(pcm[index])
                    guard sample.isFinite, abs(sample) <= 1 else {
                        throw Failure("Channel \(channel), frame \(frame), invalid sample \(sample).")
                    }
                    if !lossy, abs(sample - Double(reference[index])) > sampleTolerance {
                        throw Failure("Channel \(channel), frame \(frame), sample \(sample)/\(reference[index]), " +
                                      "tolerance \(sampleTolerance).")
                    }
                    let power = sample * sample
                    energy += power
                    moment += power * Double(frame)
                    if abs(frame - center) > probe.radius + slack { outside += power }
                }
                let measured = energy > 0 ? moment / energy : -1
                let rms = sqrt(energy / Double(2 * probe.radius))
                // Mean-square of a Hann-windowed sine is 3/16 of peak squared.
                let target = probe.peak(channel, pulse) * sqrt(3.0 / 16)
                guard abs(measured - Double(center)) <= Double(slack),
                      abs(rms - target) <= target * (lossy ? 0.30 : 0.002),
                      outside <= energy * (lossy ? 0.005 : 0.00001) else {
                    throw Failure("Channel \(channel), pulse \(pulse), center \(measured)/\(center), " +
                                  "RMS \(rms)/\(target), off-pulse energy \(outside)/\(energy).")
                }
            }
        }
    }

    private static func negativeControls(_ item: SoundShelf.Item, source: URL) async throws {
        for beforeStart in [true, false] {
            let owner = try AudioShareDirectory()
            let target = owner.url.appendingPathComponent("Cancelled.wav")
            defer { owner.discardUnpublished(target) }
            let meter = Meter()
            let task = Task {
                if beforeStart { withUnsafeCurrentTask { $0?.cancel() } }
                return try await SoundConversionEngine.write(item: item, source: source, format: .wav16,
                                                              destination: target) { fraction in
                    meter.record(fraction)
                    if !beforeStart, fraction > 0.10, fraction < 1 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await task.value
                throw Failure("Cancelled encoding completed, before start \(beforeStart).")
            } catch is CancellationError {
                if !beforeStart { try meter.verify(completed: false) }
                guard try FileManager.default.contentsOfDirectory(atPath: owner.url.path).isEmpty
                else { throw Failure("Cancellation left a partial output.") }
            }
            try Task.checkCancellation()
        }
        try await reject(.writeFailed, "Existing.wav", item, source: source, conflict: .existing)
        try await reject(.writeFailed, "Race.wav", item, source: source, conflict: .duringWrite)
        try await reject(.writeFailed, "Mismatch.m4a", item, source: source)
        var wrong = item.digest
        wrong[0] ^= 1
        let forged = try SoundShelf.Item(id: item.id, title: item.title, duration: item.duration, bytes: item.bytes,
                                         fileExtension: source.pathExtension, digest: wrong, added: item.added)
        try await reject(.invalidSource, "Digest.wav", forged, source: source)
    }

    private enum Conflict: Sendable { case none, existing, duringWrite }

    private static func reject(_ reason: SoundConversionPlan.Issue, _ name: String, _ item: SoundShelf.Item,
                               source: URL, conflict: Conflict = .none) async throws {
        let owner = try AudioShareDirectory()
        let target = owner.url.appendingPathComponent(name)
        defer { owner.discardUnpublished(target) }
        let sentinel = Data("Keep this file".utf8)
        if conflict == .existing { try sentinel.write(to: target, options: .withoutOverwriting) }
        do {
            _ = try await SoundConversionEngine.write(item: item, source: source, format: .wav16,
                                                       destination: target) { fraction in
                // Simulate another writer claiming the name after initial checks.
                // The exact sentinel must still exist when conversion returns.
                if conflict == .duringWrite, fraction >= 0.5, fraction < 1 {
                    try? sentinel.write(to: target, options: .withoutOverwriting)
                }
            }
            throw Failure("\(name) unexpectedly succeeded.")
        } catch let issue as SoundConversionPlan.Issue {
            guard issue == reason else { throw Failure("\(name) returned \(issue), expected \(reason).") }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: owner.url.path)
        guard files == (conflict == .none ? [] : [name]) else { throw Failure("\(name) left \(files).") }
        if conflict != .none, try Data(contentsOf: target) != sentinel { throw Failure("\(name) was overwritten.") }
    }
}
#endif
