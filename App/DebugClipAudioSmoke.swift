// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CryptoKit
import EditingCore

/// Real staged imports and the real playback composition. The known absent
/// attack in the diagnostic file distinguishes source trim from timeline trim.
@MainActor
enum DebugClipAudioSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private struct Levels {
        let first: Double
        let middle: Double
        let skipped: Double
        let last: Double
        let peak: Double
    }

    /// Independent, planar readback. Only the small diagnostic WAVs are
    /// loaded as a whole. Production always streams in bounded chunks.
    private static func levels(_ url: URL, frames: Int) throws -> Levels {
        let file = try AVAudioFile(forReading: url)
        guard file.fileFormat.channelCount == 2, file.fileFormat.sampleRate == 48_000,
              file.fileFormat.commonFormat == .pcmFormatFloat32, file.length == Int64(frames),
              frames > 0, frames <= 144_000, !file.processingFormat.isInterleaved,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(frames))
        else { throw Failure(detail: "Incorrect clip WAV format or duration.") }
        try file.read(into: buffer)
        guard buffer.frameLength == UInt32(frames), let values = buffer.floatChannelData
        else { throw Failure(detail: "Incomplete clip WAV readback.") }
        var peak = 0.0
        for channel in 0..<2 {
            for index in 0..<frames {
                let value = Double(values[channel][index])
                guard value.isFinite else { throw Failure(detail: "Nonfinite rendered frame.") }
                peak = max(peak, abs(value))
            }
        }
        func rms(_ milliseconds: Int) -> Double {
            let from = milliseconds * 48
            let end = from + 40 * 48
            guard end <= frames else { return 0 }
            var sum = 0.0
            for channel in 0..<2 {
                for index in from..<end {
                    let sample = Double(values[channel][index])
                    sum += sample * sample
                }
            }
            return sqrt(sum / Double(2 * (end - from)))
        }
        return Levels(first: rms(250), middle: rms(1_250), skipped: rms(2_250),
                      last: rms(2_750), peak: peak)
    }

    /// Embed 1.5 s of generated sound half a second into a three-second
    /// movie. The exported clip keeps the original delay and its empty tail.
    private static func checkMovie(video: URL, audio: URL, in folder: URL) async throws {
        let composition = AVMutableComposition()
        let picture = AVURLAsset(url: video)
        let sound = AVURLAsset(url: audio)
        guard let frames = try await picture.loadTracks(withMediaType: .video).first,
              let voice = try await sound.loadTracks(withMediaType: .audio).first,
              let videoLane = composition.addMutableTrack(withMediaType: .video,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioLane = composition.addMutableTrack(withMediaType: .audio,
                                                           preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure(detail: "Cannot construct a delayed video source.") }
        try videoLane.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 1_800, timescale: 600)),
                                      of: frames, at: .zero)
        try audioLane.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 900, timescale: 600)),
                                      of: voice, at: CMTime(value: 300, timescale: 600))
        guard let writer = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure(detail: "Cannot export a delayed video source.") }
        let url = folder.appendingPathComponent("delayed.mov")
        try await writer.export(to: url, as: .mov)
        let imported = try await MediaPipeline.importFile(url)
        defer { try? MediaPipeline.discardUncommittedImport(imported) }
        let staged = try MediaPipeline.mediaURL(for: imported)
        let digest = SHA256.hash(data: try Data(contentsOf: staged))
        let clip = Clip(assetID: imported.id, sourceDurationTicks: 1_800)
        let wave = folder.appendingPathComponent("movie.wav")
        let bytes = try await ClipAudioRender.write(asset: imported, clip: clip, gainPercent: 100,
                                                    fadeIn: 0, fadeOut: 0, changed: false,
                                                    destination: wave, progress: { _ in })
        let mixed = try levels(wave, frames: 144_000)
        guard bytes == 1_152_000, mixed.first < 0.001, mixed.middle > 0.2,
              mixed.skipped < 0.001, mixed.last < 0.001,
              SHA256.hash(data: try Data(contentsOf: staged)) == digest
        else { throw Failure(detail: "Video delay, trailing silence or original bytes changed. \(mixed)") }
    }

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Angel-Clip-Mix-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let source = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: source) }
        let audio = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        let staged = try MediaPipeline.mediaURL(for: audio)
        let before = try Data(contentsOf: staged)
        guard audio.kind == .audio, audio.durationTicks >= 3_600,
              try Data(contentsOf: source) == before else { throw Failure(detail: "Invalid diagnostic import.") }
        let clip = Clip(assetID: audio.id, sourceStartTicks: 600, sourceDurationTicks: 1_800,
                        timelineStartTicks: 4_200, track: 3)

        func export(_ name: String, _ selected: Clip, gain: Int, fadeIn: Int64 = 0,
                    fadeOut: Int64 = 0, changed: Bool = true, frames: Int = 144_000) async throws -> Levels {
            let url = folder.appendingPathComponent(name + ".wav")
            do {
                let bytes = try await ClipAudioRender.write(asset: audio, clip: selected, gainPercent: gain,
                                                            fadeIn: fadeIn, fadeOut: fadeOut, changed: changed,
                                                            destination: url, progress: { _ in })
                guard bytes == Int64(frames) * 8 else { throw Failure(detail: "Incorrect payload size.") }
                return try levels(url, frames: frames)
            } catch {
                throw Failure(detail: "Clip audio \(name) failed. \(error.localizedDescription)")
            }
        }

        // At source 3.24 s there is no attack, unlike the one at 2.24 s.
        // The three-second extraction starts exactly one second into the source.
        let baseline = try await export("trim", clip, gain: 0, changed: false)
        guard baseline.first > 0.2, baseline.middle > 0.2, baseline.last > 0.2, baseline.skipped < 0.001
        else { throw Failure(detail: "Clip source offset or attack timing was lost. \(baseline)") }
        let draft = try await export("draft", clip, gain: 50, fadeIn: 600, fadeOut: 600)
        guard (0.07...0.22).contains(draft.first / baseline.first),
              (0.46...0.54).contains(draft.middle / baseline.middle),
              (0.05...0.20).contains(draft.last / baseline.last), draft.skipped < 0.001
        else { throw Failure(detail: "Clip gain or fades do not match. \(baseline) \(draft)") }
        let muted = try await export("mute", clip, gain: 0)
        guard muted.peak < 0.00001 else { throw Failure(detail: "Mute leaked signal. \(muted.peak)") }

        var inherited = clip
        inherited.audioEnvelope = ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 2_400,
                                                   gainPercent: 80, fadeInTicks: 1_200, fadeOutTicks: 0)
        let saved = try await export("inherited", inherited, gain: 0, changed: false)
        guard (0.44...0.57).contains(saved.first / baseline.first),
              (0.75...0.85).contains(saved.middle / baseline.middle)
        else { throw Failure(detail: "Trimmed source envelope was restarted or ignored. \(saved)") }
        var fast = clip
        fast.playbackSpeed = .double
        let sped = try await export("double", fast, gain: 100, frames: 72_000)
        guard sped.peak > 0.1 else { throw Failure(detail: "The retimed clip is silent.") }

        let protected = folder.appendingPathComponent("keep.wav")
        let marker = Data([13, 37, 91])
        try marker.write(to: protected, options: .withoutOverwriting)
        do {
            _ = try await ClipAudioRender.write(asset: audio, clip: clip, gainPercent: 50, fadeIn: 0,
                                                fadeOut: 0, changed: true, destination: protected, progress: { _ in })
            throw Failure(detail: "An existing destination was accepted.")
        } catch AudioFileIssue.writeFailed {}
        guard try Data(contentsOf: protected) == marker else { throw Failure(detail: "Destination overwritten.") }

        let refused = folder.appendingPathComponent("refused.wav")
        do {
            _ = try await ClipAudioRender.write(asset: audio, clip: clip, gainPercent: 50, fadeIn: 1_000,
                                                fadeOut: 1_000, changed: true, destination: refused, progress: { _ in })
            throw Failure(detail: "Overlapping fades were accepted.")
        } catch ClipAudioIssue.unsupported {}

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ClipAudioRender.write(asset: audio, clip: clip, gainPercent: 50, fadeIn: 0,
                                                   fadeOut: 0, changed: true, destination: refused, progress: { _ in })
        }
        do {
            _ = try await cancelled.value
            throw Failure(detail: "A cancelled render was published.")
        } catch is CancellationError {}

        let movie = try await DemoFixture.make()
        defer { try? fm.removeItem(at: movie) }
        let silent = try await MediaPipeline.importFile(movie)
        defer { try? MediaPipeline.discardUncommittedImport(silent) }
        let silentClip = Clip(assetID: silent.id, sourceDurationTicks: 600)
        do {
            _ = try await ClipAudioRender.write(asset: silent, clip: silentClip, gainPercent: 100,
                                                fadeIn: 0, fadeOut: 0, changed: false,
                                                destination: refused, progress: { _ in })
            throw Failure(detail: "Video without an audio track produced a WAV.")
        } catch ClipAudioIssue.noAudio {}

        try await checkMovie(video: movie, audio: source, in: folder)
        guard !fm.fileExists(atPath: refused.path), clip.audioEnvelope == nil,
              clip.timelineStartTicks == 4_200,
              SHA256.hash(data: try Data(contentsOf: staged)) == SHA256.hash(data: before),
              try Data(contentsOf: source) == before else { throw Failure(detail: "Source or clip changed.") }
        return "Clip WAV verified. Trim 144000 frames, double speed 72000, 50% gain, both fades, mute, inherited anchor, cancellation, existing destination, silent video, delayed MOV and original digests."
    }
}
#endif
