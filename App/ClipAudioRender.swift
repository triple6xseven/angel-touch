// SPDX-License-Identifier: MIT
import Foundation
import Darwin
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import EditingCore

enum ClipAudioIssue: LocalizedError {
    case noAudio, unsupported, verification

    var errorDescription: String? {
        switch self {
        case .noAudio: proText("This clip has no audio in the selected interval.")
        case .unsupported: proText("This clip or mix cannot be rendered as audio.")
        case .verification: proText("The rendered audio did not pass verification. No file was published.")
        }
    }
}

/// Render only the selected clip through the editor's composition, preserving
/// its native time mapping and source-anchored ramps. The caller owns staging.
enum ClipAudioRender {
    private typealias Plan = ClipAudioExportPlan
    private typealias Progress = @Sendable (Double) -> Void
    private static let rate = Plan.sampleRate
    private static let stride = Int(Plan.bytesPerFrame)

    static func write(asset: MediaAsset, clip: Clip, gainPercent: Int, fadeIn: Int64, fadeOut: Int64,
                      changed: Bool, destination: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            let plan = try Plan(asset: asset, clip: clip, gainPercent: gainPercent,
                                fadeIn: fadeIn, fadeOut: fadeOut, changed: changed)
            return try await render(asset: asset, plan: plan, to: destination, progress: progress)
        }
        do {
            let bytes = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            return bytes
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            if let error = error as? AudioFileIssue { throw error }
            if let error = error as? ClipAudioIssue { throw error }
            if let error = error as? Plan.Issue {
                switch error {
                case .tooLarge: throw AudioFileIssue.tooLarge
                case .noAudio: throw ClipAudioIssue.noAudio
                case .discontinuity: throw ClipAudioIssue.verification
                case .unsupported: break
                }
            }
            throw ClipAudioIssue.unsupported
        }
    }

    /// The prepared composition belongs exclusively to this worker after
    /// preparation. Keep its original assets alive through the final read.
    private struct Prepared: @unchecked Sendable {
        let owner: PreparedMedia
        let composition: AVAsset
        let mix: AVAudioMix?
        let pitch: AVAudioTimePitchAlgorithm

        @MainActor init(_ plan: Plan) async throws {
            let prepared = try await MediaPipeline.prepare(plan.project)
            let item = prepared.makePlayerItem()
            owner = prepared
            composition = item.asset
            mix = item.audioMix
            pitch = item.audioTimePitchAlgorithm
        }
    }

    private static func render(asset: MediaAsset, plan: Plan, to destination: URL,
                               progress: @escaping Progress) async throws -> Int64 {
        try Task.checkCancellation()
        guard destination.isFileURL, destination.pathExtension.lowercased() == "wav",
              (destination.host ?? "").isEmpty || destination.host == "localhost",
              !destination.path.utf8.contains(0) else { throw AudioFileIssue.writeFailed }
        var previous = stat()
        guard Darwin.lstat(destination.path, &previous) != 0, errno == ENOENT else { throw AudioFileIssue.writeFailed }
        guard let url = try? await MediaPipeline.mediaURL(for: asset),
              let stamp = EvidenceCache.key(for: url, assetID: asset.id, startTicks: 0, durationTicks: 1),
              let info = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]), info.isUbiquitousItem != true
        else { throw AudioFileIssue.invalidSource }
        func originalIsCurrent() -> Bool {
            EvidenceCache.key(for: url, assetID: asset.id, startTicks: 0, durationTicks: 1) == stamp
        }

        progress(0)
        let clip = plan.project.clips[0]
        let sourceID = try await sourceTrack(at: url, clip: clip)
        try Task.checkCancellation()
        guard originalIsCurrent() else { throw AudioFileIssue.invalidSource }
        let prepared = try await Prepared(plan)
        defer { withExtendedLifetime(prepared) {} }
        try Task.checkCancellation()
        let duration = CMTime(value: plan.durationTicks, timescale: Project.timescale)
        let tracks = try await prepared.composition.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw ClipAudioIssue.noAudio }
        let actualEnd = try await prepared.composition.load(.duration)
        guard actualEnd == duration else { throw ClipAudioIssue.verification }
        let coverage = try audioCoverage(tracks, sourceID: sourceID, plan: plan)
        let mixIDs = prepared.mix?.inputParameters.map(\.trackID) ?? []
        guard Set(mixIDs).isSubset(of: Set(tracks.map(\.trackID))),
              !mixIDs.isEmpty || (clip.velocityPlan == nil && (clip.audioEnvelope?.gainPercent ?? 100) == 100)
        else { throw ClipAudioIssue.verification }
        guard originalIsCurrent() else { throw AudioFileIssue.invalidSource }
        let reader = try AVAssetReader(asset: prepared.composition)
        reader.timeRange = CMTimeRange(start: .zero, duration: duration)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Int(rate),
            AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = prepared.mix
        if clip.playbackSpeed != nil || clip.velocityPlan != nil {
            output.audioTimePitchAlgorithm = prepared.pitch
        }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ClipAudioIssue.unsupported }
        reader.add(output)
        let digest = try await withTaskCancellationHandler(operation: {
            try await writeMix(reader, output: output, coverage: coverage,
                               destination: destination, progress: progress)
        }, onCancel: { reader.cancelReading() })
        try Task.checkCancellation()
        do {
            try verify(destination, plan: plan, digest: digest, progress: progress)
        } catch let error as AudioFileIssue { throw error }
        catch {
            try Task.checkCancellation()
            throw ClipAudioIssue.verification
        }
        guard originalIsCurrent() else { throw AudioFileIssue.invalidSource }
        try Task.checkCancellation()
        progress(1)
        return plan.payload
    }

    /// Match the first audio track chosen by MediaPipeline, including for a
    /// multilingual movie. A clip entirely outside its audio has no export.
    private static func sourceTrack(at url: URL, clip: Clip) async throws -> CMPersistentTrackID {
        let original = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        return try await withTaskCancellationHandler(operation: {
            let protected = try await original.load(.hasProtectedContent)
            guard !protected, try await original.load(.isReadable) else { throw ClipAudioIssue.unsupported }
            guard let track = try await original.loadTracks(withMediaType: .audio).first
            else { throw ClipAudioIssue.noAudio }
            let actual = try await track.load(.timeRange)
            let selection = CMTimeRange(start: CMTime(value: clip.sourceStartTicks, timescale: Project.timescale),
                                        duration: CMTime(value: clip.sourceDurationTicks, timescale: Project.timescale))
            let overlap = CMTimeRangeGetIntersection(actual, otherRange: selection)
            guard overlap.isValid, overlap.duration > .zero else { throw ClipAudioIssue.noAudio }
            let segments = try await track.load(.segments)
            guard segments.count <= 30_000 else { throw ClipAudioIssue.unsupported }
            guard segments.isEmpty || segments.contains(where: { segment in
                let part = CMTimeRangeGetIntersection(segment.timeMapping.target, otherRange: overlap)
                return !segment.isEmpty && part.isValid && part.duration.isNumeric && part.duration > .zero
            }) else { throw ClipAudioIssue.noAudio }
            return track.trackID
        }, onCancel: { original.cancelLoading() })
    }

    private static func frame(_ time: CMTime) throws -> Int64 {
        guard time.isNumeric, time.epoch == 0 else { throw ClipAudioIssue.verification }
        let scaled = CMTimeConvertScale(time, timescale: rate, method: .roundHalfAwayFromZero)
        guard scaled.isNumeric, scaled.epoch == 0 else { throw ClipAudioIssue.verification }
        return scaled.value
    }

    private static func audioCoverage(_ tracks: [AVAssetTrack], sourceID: CMPersistentTrackID,
                                      plan: Plan) throws -> Plan.Coverage {
        var ranges: [Range<Int64>] = []
        for track in tracks {
            guard let lane = track as? AVCompositionTrack else { throw ClipAudioIssue.verification }
            for segment in lane.segments where !segment.isEmpty {
                try Task.checkCancellation()
                let target = segment.timeMapping.target
                let low = try frame(target.start)
                let high = try frame(CMTimeRangeGetEnd(target))
                guard segment.sourceTrackID == sourceID, low < high else { throw ClipAudioIssue.verification }
                ranges.append(low..<high)
            }
        }
        return try Plan.Coverage(plan: plan, intervals: ranges)
    }

    private static func writeMix(_ reader: AVAssetReader, output: AVAssetReaderAudioMixOutput,
                                 coverage: Plan.Coverage, destination: URL,
                                 progress: @escaping Progress) async throws -> SHA256.Digest {
        try Task.checkCancellation()
        guard reader.startReading() else { throw ClipAudioIssue.unsupported }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let sink = try Sink(destination, coverage: coverage, progress: progress)
        var emptyCount = 0
        while true {
            try Task.checkCancellation()
            let prior = sink.written
            let more = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                try sink.consume(sample)
                return true
            }
            if !more { break }
            emptyCount = sink.written == prior ? emptyCount + 1 : 0
            guard emptyCount < 128 else { throw ClipAudioIssue.verification }
        }
        // Some readers transition to completed just after reporting EOF.
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw ClipAudioIssue.verification }
        return try sink.finish()
    }

    /// The system WAV writer is opened without eraseFile. The byte stream
    /// already has its final mix, sample rate, timing and channel layout.
    private final class Sink {
        private var handle: AudioFileID?
        private var digest = SHA256()
        private let coverage: Plan.Coverage
        private let progress: Progress
        private var lastProgress = 0.0
        private(set) var written: Int64 = 0

        init(_ url: URL, coverage: Plan.Coverage, progress: @escaping Progress) throws {
            self.coverage = coverage
            self.progress = progress
            var format = AudioStreamBasicDescription(
                mSampleRate: Double(ClipAudioRender.rate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
                mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
            )
            guard AudioFileCreateWithURL(url as CFURL, kAudioFileWAVEType, &format,
                                         .dontPageAlignAudioData, &handle) == noErr, handle != nil
            else { throw AudioFileIssue.writeFailed }
        }

        deinit {
            if let handle { _ = AudioFileClose(handle) }
        }

        private func write(_ base: UnsafeRawPointer, count: Int) throws {
            try Task.checkCancellation()
            guard let handle, count > 0, count <= Int(ClipAudioRender.rate) * 4, Int64(count) <= coverage.frames - written
            else { throw ClipAudioIssue.verification }
            let bytes = count * ClipAudioRender.stride
            var packets = UInt32(count)
            guard AudioFileWritePackets(handle, false, UInt32(bytes), nil, written, &packets, base) == noErr,
                  packets == UInt32(count) else { throw AudioFileIssue.writeFailed }
            digest.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytes))
            written += Int64(count)
            let fraction = 0.5 * Double(written) / Double(coverage.frames)
            if fraction - lastProgress >= 0.005 {
                lastProgress = fraction
                progress(fraction)
            }
        }

        private func fillEmptyEdit(to target: Int64) throws {
            guard coverage.allowsSilence(from: written, to: target) else { throw ClipAudioIssue.verification }
            guard written < target else { return }
            let zeros = [Float](repeating: 0, count: 8_192 * 2)
            try zeros.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { throw ClipAudioIssue.verification }
                while written < target {
                    try write(base, count: Int(min(8_192, target - written)))
                }
            }
        }

        func consume(_ sample: CMSampleBuffer) throws {
            let count = CMSampleBufferGetNumSamples(sample)
            let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            let duration = CMSampleBufferGetOutputDuration(sample)
            guard CMSampleBufferDataIsReady(sample), count > 0, count <= Int(ClipAudioRender.rate) * 4,
                  duration.isNumeric, duration >= .zero,
                  let format = CMSampleBufferGetFormatDescription(sample),
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  ClipAudioRender.isExpectedPCM(pcm),
                  try ClipAudioRender.frame(CMSampleBufferGetDuration(sample)) == Int64(count)
            else { throw ClipAudioIssue.verification }
            let raw = try ClipAudioRender.frame(CMSampleBufferGetPresentationTimeStamp(sample))
            guard let part = try coverage.slice(rawStart: raw, count: count, outputStart: ClipAudioRender.frame(start),
                                                outputEnd: ClipAudioRender.frame(start + duration), written: written)
            else { return }
            try fillEmptyEdit(to: part.start)
            try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,
                                           flags: .audioBufferListAssure16ByteAlignment) { list, _ in
                guard list.count == 1, list[0].mNumberChannels == 2,
                      Int(list[0].mDataByteSize) >= count * ClipAudioRender.stride, let base = list[0].mData
                else { throw ClipAudioIssue.verification }
                let first = base.advanced(by: part.samples.lowerBound * ClipAudioRender.stride)
                let values = UnsafeBufferPointer(start: first.assumingMemoryBound(to: Float.self),
                                                 count: part.samples.count * 2)
                guard values.allSatisfy(\.isFinite) else { throw ClipAudioIssue.verification }
                try write(first, count: part.samples.count)
            }
        }

        func finish() throws -> SHA256.Digest {
            try fillEmptyEdit(to: coverage.frames)
            guard let published = handle, written == coverage.frames else { throw ClipAudioIssue.verification }
            handle = nil
            guard AudioFileClose(published) == noErr else { throw AudioFileIssue.writeFailed }
            return digest.finalize()
        }
    }

    private static func isExpectedPCM(_ stream: AudioStreamBasicDescription) -> Bool {
        stream.mFormatID == kAudioFormatLinearPCM && stream.mSampleRate == Double(rate) &&
            stream.mChannelsPerFrame == 2 && stream.mBytesPerFrame == UInt32(stride) &&
            stream.mBitsPerChannel == 32 && stream.mFormatFlags & kAudioFormatFlagIsFloat != 0 &&
            stream.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved |
                                    kAudioFormatFlagIsSignedInteger) == 0
    }

    private static func verify(_ url: URL, plan: Plan, digest: SHA256.Digest, progress: Progress) throws {
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1, info.st_size > plan.payload else { throw ClipAudioIssue.verification }
        guard info.st_size <= AudioFilePlan.maximumFileBytes else { throw AudioFileIssue.tooLarge }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        guard isExpectedPCM(file.fileFormat.streamDescription.pointee),
              isExpectedPCM(file.processingFormat.streamDescription.pointee),
              file.length == plan.frames,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768)
        else { throw ClipAudioIssue.verification }
        var frames: Int64 = 0
        var check = SHA256()
        var lastProgress = 0.5
        while frames < plan.frames {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(min(plan.frames - frames, Int64(buffer.frameCapacity)))
            try file.read(into: buffer, frameCount: count)
            let list = buffer.audioBufferList.pointee
            let bytes = Int(count) * stride
            guard buffer.frameLength == count, list.mNumberBuffers == 1, list.mBuffers.mNumberChannels == 2,
                  Int(list.mBuffers.mDataByteSize) >= bytes, let base = list.mBuffers.mData
            else { throw ClipAudioIssue.verification }
            check.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytes))
            frames += Int64(count)
            let fraction = 0.5 + 0.5 * Double(frames) / Double(plan.frames)
            if frames < plan.frames, fraction - lastProgress >= 0.005 {
                lastProgress = fraction
                progress(fraction)
            }
        }
        guard check.finalize() == digest, file.framePosition == plan.frames else { throw ClipAudioIssue.verification }
    }
}
