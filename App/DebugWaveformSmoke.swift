// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import EditingCore

/// Native AVAssetReader controls. Only generated media and its disposable
/// uncommitted imports are touched, never an editor project or user file.
@MainActor
enum DebugWaveformSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    static func run() async throws -> String {
        guard AudioWaveformCache.hasNativeTiming(speed: nil, reverse: nil),
              AudioWaveformCache.hasNativeTiming(speed: NSNumber(value: 1), reverse: NSNumber(value: false)),
              !AudioWaveformCache.hasNativeTiming(speed: NSNumber(value: 2), reverse: nil),
              !AudioWaveformCache.hasNativeTiming(speed: NSNumber(value: Double.nan), reverse: nil),
              !AudioWaveformCache.hasNativeTiming(speed: nil, reverse: NSNumber(value: true))
        else { throw Failure(detail: "Incorrect native PCM timing policy.") }

        let fm = FileManager.default
        let url = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: url) }
        let audio = try await MediaPipeline.importFile(url)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        let staged = try MediaPipeline.mediaURL(for: audio)
        let bytes = try Data(contentsOf: staged)
        let cache = AudioWaveformCache()
        guard let source = await cache.source(for: audio),
              let whole = WaveformEnvelope.Tile(source: 0..<3_600, binTicks: 15),
              let trim = WaveformEnvelope.Tile(source: 120..<240, binTicks: 15),
              let invalid = WaveformEnvelope.Tile(source: 3_600..<3_615, binTicks: 15)
        else { throw Failure(detail: "Missing six-second diagnostic import.") }

        guard case .measured(let result, false) = await cache.load(source: source, tile: whole),
              result.levels.count == 240,
              result.levels[0]?.peak == 0,
              let pulse = result.levels[10], abs(pulse.peak - 0.82) < 0.002,
              abs(pulse.rms - 0.58) < 0.002,
              result.levels[130]?.peak == 0,
              case .measured(let replay, true) = await cache.load(source: source, tile: whole),
              result == replay
        else { throw Failure(detail: "PCM pulse, silence, omitted attack or cache reuse mismatch.") }
        guard case .measured(let excerpt, false) = await cache.load(source: source, tile: trim),
              excerpt.levels[2] == pulse,
              case .unavailable = await cache.load(source: source, tile: invalid),
              try Data(contentsOf: staged) == bytes
        else { throw Failure(detail: "Source trim, exclusive endpoint or original bytes mismatch.") }

        // The pulse starts at tick 144 and ends just before tick 180.
        // At 16 kHz, ticks 143 and 181 are between frames. Race three
        // trims and one duplicate against the two-slot decoder limit.
        guard let a = WaveformEnvelope.Tile(source: 143..<181, binTicks: 1),
              let b = WaveformEnvelope.Tile(source: 443..<481, binTicks: 1),
              let c = WaveformEnvelope.Tile(source: 743..<781, binTicks: 1)
        else { throw Failure(detail: "Cannot create fractional sample trims.") }
        async let first = cache.load(source: source, tile: a)
        async let repeatRead = cache.load(source: source, tile: a)
        async let middle = cache.load(source: source, tile: b)
        async let last = cache.load(source: source, tile: c)
        let reads = await (first, repeatRead, middle, last)
        guard case .measured(let head, let hit) = reads.0,
              case .measured(let duplicate, let duplicateHit) = reads.1,
              case .measured(let mid, _) = reads.2,
              case .measured(let tail, _) = reads.3,
              head == duplicate, hit != duplicateHit else {
            throw Failure(detail: "Concurrent or repeated decoder request dropped a waveform.")
        }
        for sampled in [head, mid, tail] {
            guard sampled.levels.count == 38, sampled.levels[0]?.peak == 0,
                  sampled.levels[37]?.peak == 0,
                  sampled.levels[1..<37].allSatisfy({ ($0?.peak ?? 0) > 0.75 }) else {
                throw Failure(detail: "Fractional sample trim lost a bin or leaked an adjacent peak.")
            }
        }
        var invalidName = audio
        invalidName.filename = "../" + audio.filename
        guard await cache.source(for: invalidName) == nil,
              try Data(contentsOf: staged) == bytes else {
            throw Failure(detail: "Invalid source path was accepted or the staged original changed.")
        }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cache.load(source: source, tile: whole)
        }
        guard case .unavailable = await cancelled.value else {
            throw Failure(detail: "Cancelled request published a cached waveform.")
        }

        let silentURL = try await DemoFixture.make()
        defer { try? fm.removeItem(at: silentURL) }
        let silent = try await MediaPipeline.importFile(silentURL)
        defer { try? MediaPipeline.discardUncommittedImport(silent) }
        guard let video = await cache.source(for: silent),
              case .noAudio = await cache.load(source: video, tile: trim) else {
            throw Failure(detail: "Video without a track became measured silence.")
        }

        // A genuine embedded track starts half a second after the picture.
        let movie = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? fm.removeItem(at: movie) }
        let composition = AVMutableComposition()
        for (type, input, start) in [(AVMediaType.video, silentURL, 0), (AVMediaType.audio, url, 300)] {
            let item = AVURLAsset(url: input)
            guard let track = try await item.loadTracks(withMediaType: type).first,
                  let lane = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure(detail: "Could not assemble diagnostic movie.") }
            try lane.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 3_000, timescale: 600)),
                                     of: track, at: CMTime(value: Int64(start), timescale: 600))
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure(detail: "Cannot write diagnostic movie.") }
        try await session.export(to: movie, as: .mov)
        let delayed = try await MediaPipeline.importFile(movie)
        var removedDelayed = false
        defer { if !removedDelayed { try? MediaPipeline.discardUncommittedImport(delayed) } }
        guard delayed.kind == .video, let input = await cache.source(for: delayed),
              let tile = WaveformEnvelope.Tile(source: 0..<600, binTicks: 15),
              case .measured(let measured, false) = await cache.load(source: input, tile: tile),
              measured.levels[10] == nil, measured.levels[21]?.peak == 0,
              let embedded = measured.levels[30], abs(embedded.peak - pulse.peak) < 0.002
        else { throw Failure(detail: "Delayed video audio was shifted, missing or padded as measured silence.") }

        // Invalidate only the generated copy. A stale hit must now fail.
        try MediaPipeline.discardUncommittedImport(delayed)
        removedDelayed = true
        guard case .unavailable = await cache.load(source: input, tile: tile),
              await cache.source(for: delayed) == nil else {
            throw Failure(detail: "Removed original still produced cached waveform data.")
        }
        return "Waveform: 240 PCM bins, pulse and silence, trim, delayed video, cancellation and cache verified."
    }
}
#endif
