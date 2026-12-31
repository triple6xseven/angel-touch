// SPDX-License-Identifier: MIT
#if DEBUG
@preconcurrency import AVFoundation
import CryptoKit
import CoreGraphics
import CoreVideo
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

    /// Reproduce the observed missing 19-frame tail with an actual MP4
    /// containing complete sound. Recover from the immutable original graph,
    /// not from the broken file. The same candidate is rejected before the
    /// alternate writer is allowed, and the repaired tail is decoded.
    static func checkVideoRetry(_ file: URL, project: Project, root: URL) async throws {
        let input = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let composition = AVMutableComposition()
        guard let picture = try await input.loadTracks(withMediaType: .video).first,
              let sound = try await input.loadTracks(withMediaType: .audio).first,
              let video = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Expected picture and sound for truncated-video control.") }
        let short = CMTimeRange(start: .zero, duration: CMTime(value: 820, timescale: 600))
        let soundRange = try await sound.load(.timeRange)
        try video.insertTimeRange(short, of: picture, at: .zero)
        try audio.insertTimeRange(soundRange, of: sound, at: soundRange.start)
        let candidate = root.appendingPathComponent("missing-picture-tail.mp4")
        guard let writer = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw Failure("Cannot prepare the missing-picture-tail control.") }
        try await writer.export(to: candidate, as: .mp4)
        let before = try SHA256.hash(data: Data(contentsOf: candidate))
        let required = try await MediaPipeline.prepare(project, fullResolutionStills: true)
        do {
            try await ExportTrackCoverageCheck.verify(original: required.makePlayerItem().asset,
                                                      output: candidate, expectedTicks: 1_200)
            throw Failure("Truncated picture unexpectedly passed before alternate render.")
        } catch let failure as ExportTrackCoverageCheck.Gap where failure.kind == .video {
            guard failure.interval.upperBound == Int64(ExportTrackCoverage.timescale) * 2,
                  failure.interval.lowerBound <= 42 * ExportTrackCoverage.frameTolerance else {
                throw Failure("Truncated-video control did not reproduce the missing tail: " + failure.localizedDescription)
            }
        }
        // Independently encode a genuine video-only 41-frame prefix for
        // the alternate reader. This deterministically exercises the
        // observed EOF even when the ordinary intermediate is healthy.
        let prefixGraph = AVMutableComposition()
        guard let prefixTrack = prefixGraph.addMutableTrack(withMediaType: .video,
                                                            preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure("Cannot prepare the independent prefix.")
        }
        try prefixTrack.insertTimeRange(short, of: picture, at: .zero)
        let prefix = root.appendingPathComponent("reader-41-of-60.mp4")
        guard let prefixWriter = AVAssetExportSession(asset: prefixGraph, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure("Cannot encode the independent prefix.")
        }
        try await prefixWriter.export(to: prefix, as: .mp4)
        guard try await MediaPipeline.recoverQueuedVideoCandidate(required, at: candidate, nativeCandidate: true,
                                                                  debugPicturePrefix: prefix) else {
            throw Failure("The confirmed incomplete native candidate was not replaced.")
        }
        guard try SHA256.hash(data: Data(contentsOf: candidate)) != before else {
            throw Failure("The incomplete native candidate survived alternate rendering.")
        }
        let repaired = AVURLAsset(url: candidate, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await repaired.loadTracks(withMediaType: .video).first,
              var sequence = CaptionFrameSequence(durationTicks: 1_200) else {
            throw Failure("No exact recovered picture stream.")
        }
        let reader = try AVAssetReader(asset: repaired)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure("Cannot attach repaired decoder.") }
        reader.add(output)
        guard reader.startReading() else { throw Failure("Cannot start repaired decoder.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isNumeric, pts.epoch == 0,
                  sequence.acceptNative(value: pts.value, timescale: pts.timescale) != nil,
                  CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
                  let buffer = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 180 else {
                throw Failure("Independent recovered picture grid mismatch at \(sequence.acceptedCount).")
            }
        }
        guard reader.status == .completed, sequence.isComplete, sequence.acceptedCount == 60 else {
            throw Failure("Independent recovered decoder returned \(sequence.acceptedCount)/60.")
        }
        let decoder = AVAssetImageGenerator(asset: repaired)
        decoder.requestedTimeToleranceBefore = .zero
        decoder.requestedTimeToleranceAfter = .zero
        let tick = CMTime(value: 1_140, timescale: 600)
        let result = try await decoder.image(at: tick)
        func rgb(_ x: Int) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            guard let image = result.image.cropping(to: CGRect(x: x, y: 90, width: 1, height: 1)) else {
                throw Failure("Cannot inspect the recovered terminal picture.")
            }
            try bytes.withUnsafeMutableBytes { raw in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                          bytesPerRow: 4, space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                          CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw Failure("Cannot rasterize the recovered terminal picture.")
                }
                context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return bytes
        }
        guard result.actualTime == tick, result.image.width == 320, result.image.height == 180,
              try rgb(80)[0] > 135, try rgb(240)[1] > 135,
              try await DebugAudioMixSmoke.rms(candidate, start: 1.75) > 0.04 else {
            throw Failure("The alternate render did not preserve the actual terminal picture and audio.")
        }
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
