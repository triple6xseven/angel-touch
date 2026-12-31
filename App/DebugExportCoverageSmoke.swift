// SPDX-License-Identifier: MIT
#if DEBUG
@preconcurrency import AVFoundation
import CryptoKit
import EditingCore
import Foundation

@MainActor
enum DebugExportCoverageSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        init(_ detail: String) { self.detail = detail }
        var errorDescription: String? { detail }
    }

    /// Keep a full-length picture while moving only 900 ms of the original
    /// sound to 300...1200 ms. One composition asks for that exact edit. The
    /// other requires two complete seconds and must reject the very same MP4.
    static func checkTrack(_ file: URL, root: URL) async throws {
        let original = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let picture = try await original.loadTracks(withMediaType: .video).first
        let sound = try await original.loadTracks(withMediaType: .audio).first
        let short = AVMutableComposition()
        guard let picture, let sound,
              let video = short.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = short.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Expected both tracks for the short-sound control.") }
        let length = try await picture.load(.timeRange)
        try video.insertTimeRange(length, of: picture, at: length.start)
        let range = CMTimeRange(start: CMTime(value: 240, timescale: 600),
                                duration: CMTime(value: 540, timescale: 600))
        try audio.insertTimeRange(range, of: sound, at: CMTime(value: 180, timescale: 600))
        let output = root.appendingPathComponent("short-sound.mp4")
        guard let session = AVAssetExportSession(asset: short, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure("Cannot prepare the short-sound control.") }
        try await session.export(to: output, as: .mp4)
        let result = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let total = try await result.load(.duration).seconds
        guard let exported = try await result.loadTracks(withMediaType: .audio).first
        else { throw Failure("The control has no audio track.") }
        let edits = try await exported.load(.segments).filter { !$0.isEmpty }
        let first = edits.map { $0.timeMapping.target.start.seconds }.min() ?? -1
        let last = edits.map { CMTimeRangeGetEnd($0.timeMapping.target).seconds }.max() ?? -1
        guard abs(total - 2) <= 0.04, abs(first - 0.3) < 0.05, abs(last - 1.2) < 0.05 else {
            throw Failure("Short-sound precondition failed, duration \(total), audio \(first)...\(last).")
        }
        let signal = try await DebugAudioMixSmoke.rms(output, start: 0.65)
        guard signal > 0.01 else { throw Failure("Short-sound control PCM RMS \(signal).") }
        try await ExportTrackCoverageCheck.verify(original: short, output: output, expectedTicks: 1_200, forceDecodedVideo: true, forceDecodedAudio:true)
        do {
            try await ExportTrackCoverageCheck.verify(original: original, output: output, expectedTicks: 1_200)
        } catch let failure as ExportTrackCoverageCheck.Gap where failure.kind == .audio {
            return
        }
        throw Failure("An MP4 with truncated audio was accepted as the complete timeline.")
    }

    /// Change the persisted edit without changing the attempt, sources,
    /// geometry, duration or file. A wrong journal label must never authorize
    /// sharing or deletion. The real result must survive as a recovered movie.
    static func checkJournal(_ queue: BackgroundMovieQueue, captioned: Bool) throws {
        let files = try queue.debugStorage()
        guard let real = queue.jobs.first, real.status == .completed, files.verified(real) else {
            throw Failure("Missing completed receipt before journal control.")
        }
        let output = files.output(real)
        let hash = try SHA256.hash(data: Data(contentsOf: output))
        guard var archive = try JSONSerialization.jsonObject(with: queue.state.archive()) as? [String: Any],
              var jobs = archive["jobs"] as? [[String: Any]], !jobs.isEmpty,
              var snapshot = jobs[0]["snapshot"] as? [String: Any] else {
            throw Failure("Cannot locate the snapshot in the journal control.")
        }
        if captioned {
            guard real.snapshot.captionStyle == .classic else { throw Failure("Expected classic captions.") }
            snapshot["captionStyle"] = CaptionBurnStyle.bold.rawValue
        } else {
            var project = real.snapshot.project
            guard let audio = project.clips.first(where: { $0.track == 1 }) else {
                throw Failure("Missing audio for the journal control.")
            }
            try project.setAudioEnvelope(clipID: audio.id, gainPercent: 0, fadeInTicks: 0, fadeOutTicks: 0)
            snapshot["project"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(project))
        }
        jobs[0]["snapshot"] = snapshot
        archive["jobs"] = jobs
        let data = try JSONSerialization.data(withJSONObject: archive)
        let changed = try JSONDecoder().decode(ExportJob.self, from: JSONSerialization.data(withJSONObject: jobs[0]))
        guard changed.id == real.id, changed.snapshot.id == real.snapshot.id, changed.snapshot != real.snapshot,
              changed.sourceIdentity == real.sourceIdentity, changed.preset == real.preset,
              changed.result == real.result, changed.completed == real.completed,
              files.output(changed) == output else { throw Failure("Invalid altered-journal control.") }
        let restored = try ExportQueueStore.restore(data, verified: files.verified)
        guard restored.jobs.first?.status == .interrupted, !files.verified(changed) else {
            throw Failure("The altered journal reused a receipt for a different edit.")
        }
        var denied = false
        do { try files.discard(changed) } catch { denied = true }
        let known = Set(restored.jobs.filter { $0.status == .completed }.map(\.id))
        let recovered = try files.recoveredMovies(excluding: known)
        guard denied, files.verified(real), let saved = recovered.first(where: { $0.id == real.id }),
              files.verified(saved), try SHA256.hash(data: Data(contentsOf: saved.url)) == hash
        else { throw Failure("The altered journal lost the genuine movie.") }
    }
}
#endif
