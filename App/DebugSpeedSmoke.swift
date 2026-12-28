#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import EditingCore

/// Actual native preview + MP4 decode at four playback speeds. The expected
/// object disappearance and audio energy change are known independently.
@MainActor
enum DebugSpeedSmoke {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static func frame(_ av: AVAsset, at seconds: Double,
                              composition: AVVideoComposition? = nil) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: av)
        gen.videoComposition = composition
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }

    private static func contrast(_ image: CGImage) throws -> Int {
        var sum = 0
        for y in [78, 86, 94, 102] {
            for x in [64, 72, 80, 88, 96] {
                guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
                      let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                      let data = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { throw Failure(detail: "Cannot sample retimed video.") }
                ctx.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                sum += withExtendedLifetime(ctx) { max(0, Int(data[2]) - Int(data[0])) }
            }
        }
        // Blue field has high B-R; checkerboard reduces it.
        return sum
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("AngelSpeed-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let videoURL = root.appendingPathComponent("reference.mov")
        let audioURL = root.appendingPathComponent("diagnostic.wav")
        try await DebugPrivacySmoke.writeFixture(videoURL, showUntil: 24)
        try DebugAudioMixSmoke.writeDiagnosticWave(audioURL, frequency: 440, early: 0.1, later: 0.32, length: 2)
        let video = try await MediaPipeline.importFile(videoURL)
        defer { try? MediaPipeline.discardUncommittedImport(video) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        let vOriginal = try MediaPipeline.mediaURL(for: video), aOriginal = try MediaPipeline.mediaURL(for: audio)
        let vBytes = try Data(contentsOf: vOriginal), aBytes = try Data(contentsOf: aOriginal)
        guard video.durationTicks >= 1200, audio.durationTicks >= 1200 else {
            throw Failure(detail: "Source fixture is shorter than 2 seconds.")
        }
        var captioned = video
        captioned.captionCues = [CaptionCue(startTicks: 600, durationTicks: 600, text: "LATE")]
        let speeds: [PlaybackSpeed] = [.double, .half, .quadruple, .quarter]
        var p = Project(assets: [captioned, audio], canvasWidth: 320, canvasHeight: 180)
        var at: Int64 = 0
        var probes: [(present: Double, absent: Double)] = []
        for speed in speeds {
            let videoClip = Clip(assetID: video.id, sourceDurationTicks: 1200,
                                 timelineStartTicks: at, playbackSpeed: speed)
            let audioClip = Clip(assetID: audio.id, sourceDurationTicks: 1200,
                                 timelineStartTicks: at, track: 1, playbackSpeed: speed)
            p.clips += [videoClip, audioClip]
            let duration = videoClip.timelineDurationTicks
            let start = Double(at) / 600
            probes.append((start + Double(duration) / 3000, start + Double(duration) * 0.8 / 600))
            at += duration
        }
        try p.validate()
        // Source anchored gain on the half-speed clip; with independent
        // samples the source level step must also move to the correct time.
        try p.setAudioEnvelope(clipID: p.clips[3].id, gainPercent: 50, fadeInTicks: 0, fadeOutTicks: 0)
        let originalHalf = p.clips[2]
        _ = try p.split(clipID: originalHalf.id, atTimelineTick: originalHalf.timelineStartTicks + 1200)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        guard reopened == p else { throw Failure(detail: "Playback rates lost after save/reopen.") }
        let captions = try CaptionTimeline.projected(project: reopened)
        guard captions.map(\.startTicks) == [300, 1800, 3150, 5700],
              captions.map(\.durationTicks) == [300, 1200, 150, 2400]
        else { throw Failure(detail: "Caption times did not follow the retimed source.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let movie = root.appendingPathComponent("speed.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let exported = AVURLAsset(url: movie)
        let decodedDuration = try await exported.load(.duration).seconds
        guard abs(decodedDuration - 13.5) < 0.08,
              try await exported.loadTracks(withMediaType: .audio).count == 1
        else { throw Failure(detail: "Retimed MP4 duration/audio wrong: \(decodedDuration)") }

        let raw = AVURLAsset(url: vOriginal)
        let present = try contrast(await frame(raw, at: 0.5))
        let absent = try contrast(await frame(raw, at: 1.5))
        guard absent - present > 1500 else { throw Failure(detail: "Fixture lacks positive/negative picture contrast.") }
        let player = prepared.makePlayerItem()
        for probe in probes {
            let on = try contrast(await frame(exported, at: probe.present))
            let off = try contrast(await frame(exported, at: probe.absent))
            let preview = try contrast(await frame(player.asset, at: probe.present, composition: player.videoComposition))
            guard off - on > 1200, abs(preview - on) < 650 else {
                throw Failure(detail: "Retimed picture/preview mismatch: \(probe.present)s, \(on) vs \(off), preview \(preview).")
            }
        }
        let fastQuiet = try await DebugAudioMixSmoke.rms(movie, start: 0.1)
        let fastLoud = try await DebugAudioMixSmoke.rms(movie, start: 0.65)
        let slowQuiet = try await DebugAudioMixSmoke.rms(movie, start: 1.5)
        let slowLoud = try await DebugAudioMixSmoke.rms(movie, start: 3.5)
        guard fastQuiet > 0.01, fastLoud > fastQuiet * 1.8,
              slowQuiet > 0.004, slowLoud > slowQuiet * 1.8,
              (0.25...0.8).contains(slowLoud / fastLoud),
              try Data(contentsOf: vOriginal) == vBytes, try Data(contentsOf: aOriginal) == aBytes
        else { throw Failure(detail: "Retimed source audio/gain or original preservation failed: \(fastQuiet), \(fastLoud), \(slowQuiet), \(slowLoud).") }
        return "Native 13.5s MP4 at 2×, 0.5×, 4× and 0.25×; observed disappearance in all four, preview/decoded parity, four caption intervals, source gain step aligned at both tested rates, split/reopen and original bytes preserved. RMS fast \(fastQuiet)→\(fastLoud), slow \(slowQuiet)→\(slowLoud). No pitch or optical-flow guarantee."
    }
}
#endif
