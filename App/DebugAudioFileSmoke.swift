// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CryptoKit
@preconcurrency import AVFoundation

/// Two independently identifiable AAC streams plus a delayed PCM control.
/// All media is generated for this invocation. The fixture never opens a draft.
enum DebugAudioFileSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        init(_ detail: String) { self.detail = detail }
        var errorDescription: String? { detail }
    }

    private static let rate = 48_000
    private static let length = CMTime(value: 2, timescale: 1)

    /// The caller owns the returned movie and removes just this file.
    static func makeMovie() async throws -> URL {
        let fm = FileManager.default
        let scratch = try folder()
        defer { try? fm.removeItem(at: scratch) }
        let picture = try await DemoFixture.make()
        defer { try? fm.removeItem(at: picture) }
        let audio = [scratch.appendingPathComponent("left-first.m4a"),
                     scratch.appendingPathComponent("right-first.m4a")]
        for (index, url) in audio.enumerated() {
            try Task.checkCancellation()
            try pulses(at: url, reverse: index == 1)
        }
        let movie = fm.temporaryDirectory.appendingPathComponent("Stereo-\(UUID().uuidString).mov")
        guard !fm.fileExists(atPath: movie.path) else { throw Failure("Movie path already in use.") }
        do {
            try await assemble(picture: picture, audio: audio, delay: .zero, to: movie)
            try Task.checkCancellation()
            return movie
        } catch {
            try? fm.removeItem(at: movie)
            throw error
        }
    }

    private static func folder() throws -> URL {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("AudioCheck-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// The same diagnostic frequency throughout. Channel and onset identify each stream.
    private static func pulses(at url: URL, reverse: Bool, lossless: Bool = false) throws {
        var settings: [String: Any] = [
            AVFormatIDKey: lossless ? kAudioFormatAppleLossless : kAudioFormatMPEG4AAC,
            AVSampleRateKey: Double(rate), AVNumberOfChannelsKey: 2
        ]
        if lossless { settings[AVEncoderBitDepthHintKey] = 16 }
        else { settings[AVEncoderBitRateKey] = 192_000 }
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        defer { file.close() }
        let count = AVAudioFrameCount(rate * 2)
        guard file.processingFormat.channelCount == 2, !file.processingFormat.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count),
              let channels = buffer.floatChannelData else { throw Failure("No stereo generator buffer.") }
        buffer.frameLength = count
        for channel in 0..<2 {
            let slot = reverse ? 1 - channel : channel
            let center = slot * rate + (reverse ? 36_000 : 14_400)
            for frame in 0..<Int(count) {
                let t = frame - center
                let envelope = min(1.0, max(0.0, Double(4_800 - abs(t)) / 480.0))
                let phase = Double(t) * 2_000 * Double.pi / Double(rate)
                channels[channel][frame] = Float(0.6 * envelope * sin(phase))
            }
        }
        try file.write(from: buffer)
    }

    private static func assemble(picture: URL, audio: [URL], delay: CMTime, to movie: URL) async throws {
        let composition = AVMutableComposition()
        for url in [picture] + audio {
            let type: AVMediaType = url == picture ? .video : .audio
            let start: CMTime = type == .audio ? delay : .zero
            let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let track = try await source.loadTracks(withMediaType: type).first,
                  let lane = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure("Cannot create independent movie tracks.") }
            let range = try await track.load(.timeRange)
            let span = CMTimeRange(start: range.start, duration: min(range.duration, length - start))
            try lane.insertTimeRange(span, of: track, at: start)
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mov) else { throw Failure("No QuickTime passthrough.") }
        try await session.export(to: movie, as: .mov)
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let root = try folder()
        defer { try? fm.removeItem(at: root) }
        let movie = try await makeMovie()
        defer { try? fm.removeItem(at: movie) }
        let original = try SHA256.hash(data: Data(contentsOf: movie))
        let source = AVURLAsset(url: movie, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await source.loadTracks(withMediaType: .audio)
        guard tracks.count == 2, tracks[0].trackID != tracks[1].trackID,
              let video = try await source.loadTracks(withMediaType: .video).first,
              let format = try await video.load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264
        else { throw Failure("The source requires H.264 and two separate AAC tracks.") }

        var identities = Set<Int>()
        var packetBytes: Int64 = 0
        var floatFrames: Int64 = 0
        for track in tracks {
            let duration = try await inspect(track, wave: false)
            let packets = try payload(source, track, pcm: false)
            let levels = try stereoLevels(payload(source, track, pcm: true))
            let active = levels.indices.filter { levels[$0] > 0.22 }
            guard (active == [0, 5] || active == [3, 6]), identities.insert(active[0]).inserted,
                  levels.indices.allSatisfy({ active.contains($0) || levels[$0] < 0.02 })
            else { throw Failure("Invalid stereo pulse pattern \(levels).") }

            for wave in [false, true] {
                let ext = wave ? "wav" : "m4a"
                let target = root.appendingPathComponent("track-\(track.trackID).\(ext)")
                let bytes: Int64
                do {
                    bytes = try await write(movie, track.trackID, target, wave: wave)
                } catch let issue as AudioFileIssue {
                    throw Failure("\(ext), AAC track \(track.trackID) failed with \(issue).")
                }
                let file = AVURLAsset(url: target, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                let audio = try await file.loadTracks(withMediaType: .audio)
                guard bytes > 0, audio.count == 1, try await file.loadTracks(withMediaType: .video).isEmpty
                else { throw Failure("Expected a single audio stream in \(ext).") }
                let actual = try await inspect(audio[0], wave: wave)
                guard abs(actual - duration) <= 1.0 / Double(rate) + 1e-8 else {
                    throw Failure("\(ext) duration changed from \(duration) to \(actual).")
                }
                let pcm = try payload(file, audio[0], pcm: true)
                let measured = try stereoLevels(pcm)
                guard zip(levels, measured).allSatisfy({ abs($0.0 - $0.1) < 0.015 }) else {
                    throw Failure("Wrong \(ext) channel or track \(track.trackID), measured \(measured).")
                }
                if wave {
                    guard Int64(pcm.count) == bytes, abs(Double(bytes / 8) - duration * Double(rate)) <= 1
                    else { throw Failure("Incorrect float WAV sample count \(bytes / 8).") }
                    floatFrames += bytes / 8
                } else {
                    guard Int64(packets.count) == bytes, try payload(file, audio[0], pcm: false) == packets
                    else { throw Failure("AAC packet bytes changed.") }
                    packetBytes += bytes
                }
            }
        }
        try await negativeControls(source: movie, audio: tracks[0].trackID, video: video.trackID, root: root)
        try await delayedControl(picture: movie, root: root)
        try await losslessControl(picture: movie, root: root)
        guard try SHA256.hash(data: Data(contentsOf: movie)) == original else { throw Failure("Movie SHA-256 changed.") }
        try Task.checkCancellation()
        return "Verified 2 AAC tracks · 48 kHz stereo · \(packetBytes) AAC bytes · \(floatFrames) float frames · delayed PCM · ALAC · SHA-256 unchanged"
    }

    private static func inspect(_ track: AVAssetTrack, wave: Bool) async throws -> Double {
        let duration = try await track.load(.timeRange).duration.seconds
        guard duration.isFinite, abs(duration - 2) < 0.05,
              let format = try await track.load(.formatDescriptions).first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              stream.mChannelsPerFrame == 2, stream.mSampleRate == Double(rate),
              stream.mFormatID == (wave ? kAudioFormatLinearPCM : kAudioFormatMPEG4AAC),
              !wave || (stream.mBitsPerChannel == 32 && stream.mFormatFlags & kAudioFormatFlagIsFloat != 0)
        else { throw Failure("Expected two seconds of stereo AAC-LC or float WAV at 48 kHz.") }
        return duration
    }

    /// Independent, bounded readback for these two-second fixtures only.
    private static func payload(_ asset: AVAsset, _ track: AVAssetTrack, pcm: Bool) throws -> Data {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcm ? settings : nil)
        guard reader.canAdd(output) else { throw Failure("Cannot read back track.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot start readback.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var result = Data()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure("Missing audio bytes.") }
            let count = CMBlockBufferGetDataLength(block)
            guard count > 0, count <= 2_000_000 - result.count else { throw Failure("Unexpected payload size.") }
            var chunk = Data(count: count)
            let status = chunk.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: address)
            }
            guard status == noErr else { throw Failure("Cannot copy readback bytes.") }
            result.append(chunk)
        }
        guard reader.status == .completed, !result.isEmpty else { throw reader.error ?? Failure("Incomplete stream.") }
        return result
    }

    /// Eight RMS readings, one per channel in four disjoint windows. A swapped
    /// channel, a mono sum or always selecting the first track must all fail.
    private static func stereoLevels(_ bytes: Data) throws -> [Double] {
        guard bytes.count.isMultiple(of: 8), (92_000...100_000).contains(bytes.count / 8)
        else { throw Failure("Unexpected stereo frame count \(bytes.count / 8).") }
        return bytes.withUnsafeBytes { raw -> [Double] in
            var levels = [Double]()
            for center in [14_400, 36_000, 62_400, 84_000] {
                for channel in 0..<2 {
                    var energy = 0.0
                    for frame in (center - 1_200)..<(center + 1_200) {
                        let value = raw.loadUnaligned(fromByteOffset: frame * 8 + channel * 4, as: Float.self)
                        energy += Double(value) * Double(value)
                    }
                    levels.append(sqrt(energy / 2_400))
                }
            }
            return levels
        }
    }

    /// Progress can arrive on the export worker. Keep the fixture independent
    /// of the application's main-actor progress presentation.
    private final class Meter: @unchecked Sendable {
        private let lock = NSLock()
        private var last: Double?
        private var valid = true

        func observe(_ value: Double) {
            lock.lock()
            defer { lock.unlock() }
            if !(0...1).contains(value) || value < (last ?? 0) || (last == nil && value != 0) {
                valid = false
            }
            last = value
        }

        func completed() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return valid && last == 1
        }
    }

    private static func write(_ source: URL, _ id: CMPersistentTrackID, _ destination: URL,
                              wave: Bool) async throws -> Int64 {
        let meter = Meter()
        let bytes: Int64
        if wave {
            bytes = try await AudioWaveCopy.write(source: source, trackID: id, destination: destination,
                                                  progress: { meter.observe($0) })
        } else {
            bytes = try await AudioPacketCopy.write(source: source, trackID: id, destination: destination,
                                                    progress: { meter.observe($0) })
        }
        guard meter.completed() else { throw Failure("Invalid progress for track \(id).") }
        return bytes
    }

    private static func mustReject(_ source: URL, _ id: CMPersistentTrackID, _ destination: URL,
                                   wave: Bool, expected: AudioFileIssue) async throws {
        do {
            _ = try await write(source, id, destination, wave: wave)
        } catch let issue as AudioFileIssue {
            switch (issue, expected) {
            case (.noTrack, .noTrack), (.unsupported, .unsupported), (.invalidSource, .invalidSource),
                 (.writeFailed, .writeFailed): return
            default: throw Failure("Expected \(expected) for track \(id), got \(issue).")
            }
        }
        throw Failure("Unexpected success, expected \(expected) for track \(id).")
    }

    private static func negativeControls(source: URL, audio: CMPersistentTrackID, video: CMPersistentTrackID,
                                         root: URL) async throws {
        for wave in [false, true] {
            let ext = wave ? "wav" : "m4a"
            let reserved = root.appendingPathComponent("reserved.\(ext)")
            let sentinel = Data("Already here".utf8)
            try sentinel.write(to: reserved, options: .withoutOverwriting)
            try await mustReject(source, audio, reserved, wave: wave, expected: .writeFailed)
            guard try Data(contentsOf: reserved) == sentinel else { throw Failure("Existing \(ext) was changed.") }

            let rejected = root.appendingPathComponent("rejected.\(ext)")
            let missing = root.appendingPathComponent("missing.mov")
            try await mustReject(missing, audio, rejected, wave: wave, expected: .invalidSource)
            for id in [video, CMPersistentTrackID.max] {
                try await mustReject(source, id, rejected, wave: wave, expected: .noTrack)
                guard !FileManager.default.fileExists(atPath: rejected.path) else {
                    throw Failure("Invalid track published a file.")
                }
            }
            let cancelled = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await write(source, audio, rejected, wave: wave)
            }
            do {
                _ = try await cancelled.value
                throw Failure("Pre-cancelled \(ext) succeeded.")
            } catch is CancellationError {
                guard !FileManager.default.fileExists(atPath: rejected.path) else {
                    throw Failure("Cancelled \(ext) published a file.")
                }
            }
        }
    }

    private static func losslessControl(picture: URL, root: URL) async throws {
        let original = root.appendingPathComponent("lossless.m4a")
        let movie = root.appendingPathComponent("lossless.mov")
        let copy = root.appendingPathComponent("copied.m4a")
        try pulses(at: original, reverse: true, lossless: true)
        try await assemble(picture: picture, audio: [original], delay: .zero, to: movie)
        let input = AVURLAsset(url: movie)
        guard let source = try await input.loadTracks(withMediaType: .audio).first,
              let format = try await source.load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(format) == kAudioFormatAppleLossless
        else { throw Failure("Expected an ALAC track on the test movie.") }
        let count = try await write(movie, source.trackID, copy, wave: false)
        let output = AVURLAsset(url: copy)
        guard let track = try await output.loadTracks(withMediaType: .audio).first else {
            throw Failure("Missing ALAC track.")
        }
        let before = try payload(input, source, pcm: false)
        guard count == Int64(before.count), try payload(output, track, pcm: false) == before,
              try payload(input, source, pcm: true) == payload(output, track, pcm: true)
        else { throw Failure("ALAC packet or decoded signal changed.") }
    }

    /// The half-second lead belongs to the video. Only the following 1.5 s of
    /// mono PCM belong in the extracted WAV. PCM cannot be copied as AAC.
    private static func delayedControl(picture: URL, root: URL) async throws {
        let pulses = try await DemoFixture.makeAudio()
        let movie = root.appendingPathComponent("delayed.mov")
        do {
            try await assemble(picture: picture, audio: [pulses], delay: CMTime(value: 1, timescale: 2), to: movie)
        } catch {
            await DemoFixture.discardAudio(at: pulses)
            throw error
        }
        await DemoFixture.discardAudio(at: pulses)
        let source = AVURLAsset(url: movie)
        guard let track = try await source.loadTracks(withMediaType: .audio).first
        else { throw Failure("Missing delayed PCM track.") }
        let target = root.appendingPathComponent("delayed.wav")
        let bytes = try await write(movie, track.trackID, target, wave: true)
        let file = try AVAudioFile(forReading: target)
        guard file.fileFormat.channelCount == 1, file.fileFormat.sampleRate == 16_000,
              file.length == 24_000, bytes == 96_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24_000)
        else { throw Failure("Delayed mono duration, channel count or payload mismatch.") }
        try file.read(into: buffer)
        guard buffer.frameLength == 24_000, let channel = buffer.floatChannelData?[0],
              abs(channel[4_000]) < 0.01, abs(channel[4_009]) > 0.75
        else { throw Failure("Delayed PCM lost its first pulse or included the movie lead.") }
        let invalid = root.appendingPathComponent("delayed.m4a")
        try await mustReject(movie, track.trackID, invalid, wave: false, expected: .unsupported)
        guard !FileManager.default.fileExists(atPath: invalid.path) else { throw Failure("PCM produced an M4A.") }
    }
}
#endif
