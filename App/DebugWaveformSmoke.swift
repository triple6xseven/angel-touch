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
        defer { try? MediaPipeline.discardUncommittedImport(delayed) }
        guard delayed.kind == .video, let input = await cache.source(for: delayed),
              let tile = WaveformEnvelope.Tile(source: 0..<600, binTicks: 15),
              case .measured(let measured, false) = await cache.load(source: input, tile: tile),
              measured.levels[10] == nil, measured.levels[21]?.peak == 0,
              let embedded = measured.levels[30], abs(embedded.peak - pulse.peak) < 0.002
        else { throw Failure(detail: "Delayed video audio was shifted, missing or padded as measured silence.") }

        // Invalidate only the generated copy. A stale hit must now fail.
        try MediaPipeline.discardUncommittedImport(delayed)
        guard case .unavailable = await cache.load(source: input, tile: tile) else {
            throw Failure(detail: "Removed original still produced cached waveform data.")
        }
        return "Waveform: 240 PCM bins, pulse and silence, trim, delayed video, cancellation and cache verified."
    }
}
#endif
