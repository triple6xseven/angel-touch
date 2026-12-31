// SPDX-License-Identifier: MIT
import Foundation
import Darwin
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Copies a single original video soundtrack. Both ends of the mux use
/// compressed samples. No composition, decoder, mixer or encoder is involved.
/// The caller owns the unique staging directory and cleanup on every error.
enum AudioPacketCopy {
    static func write(source: URL, trackID: CMPersistentTrackID, destination: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        // Reading sample buffers and waiting for the writer must never block
        // the calling view, including when it calls us directly on MainActor.
        let work = Task.detached(priority: .userInitiated) {
            try await copy(source: source, trackID: trackID, destination: destination, progress: progress)
        }
        let result = await withTaskCancellationHandler(operation: {
            await work.result
        }, onCancel: { work.cancel() })
        try Task.checkCancellation()
        return try result.get()
    }

    private static func copy(source: URL, trackID: CMPersistentTrackID, destination: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        guard local(source), let original = regularFile(source),
              let values = try? source.resourceValues(forKeys: [.isUbiquitousItemKey]),
              values.isUbiquitousItem != true else { throw AudioFileIssue.invalidSource }
        guard local(destination), destination.pathExtension.lowercased() == "m4a",
              unused(destination) else { throw AudioFileIssue.writeFailed }
        let meter = Meter(progress)
        meter.send(0)
        let selected = try await Track.open(source, choosing: trackID)
        try Task.checkCancellation()
        let count = try await mux(selected, to: destination, meter: meter)
        guard let file = regularFile(destination), file.st_size > count else { throw AudioFileIssue.verification }
        guard file.st_size <= AudioFilePlan.maximumFileBytes else { throw AudioFileIssue.tooLarge }
        meter.send(0.6)
        do {
            // Reopen both files. A successful finishWriting alone says nothing
            // about missing packets, changed packet boundaries or gapless trim.
            let before = try await Track.open(source, choosing: trackID)
            let after = try await Track.open(destination, choosing: nil)
            guard selected.interval == before.interval, selected.format == before.format,
                  before.format == after.format, after.interval.start == .zero,
                  before.interval.duration == after.interval.duration else { throw AudioFileIssue.verification }
            try compare(before, after, count: count, meter: meter)
        } catch {
            try Task.checkCancellation()
            throw AudioFileIssue.verification
        }
        try Task.checkCancellation()
        guard sameFile(original, at: source) else { throw AudioFileIssue.invalidSource }
        guard sameFile(file, at: destination) else { throw AudioFileIssue.verification }
        meter.send(1)
        return count
    }

    private static func local(_ url: URL) -> Bool {
        url.isFileURL && ((url.host ?? "").isEmpty || url.host == "localhost") &&
            !url.path.utf8.contains(0)
    }

    private static func unused(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            var info = stat()
            return Darwin.lstat(path, &info) == -1 && errno == ENOENT
        }
    }

    private static func regularFile(_ url: URL) -> stat? {
        var info = stat()
        let ok = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.lstat(path, &info) == 0
        }
        guard ok, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size > 0 else { return nil }
        return info
    }

    private static func sameFile(_ expected: stat, at url: URL) -> Bool {
        guard let current = regularFile(url) else { return false }
        return expected.st_dev == current.st_dev && expected.st_ino == current.st_ino &&
            expected.st_size == current.st_size
    }

    // Only one detached task uses this object. Bound callbacks independently
    // of packet rate. Report 100% only after both readers have reached EOF.
    private final class Meter {
        let callback: @Sendable (Double) -> Void
        private var last = -1
        init(_ callback: @escaping @Sendable (Double) -> Void) { self.callback = callback }
        func send(_ fraction: Double) {
            guard fraction.isFinite, fraction >= 0, fraction <= 1 else { return }
            let step = Int(fraction * 400)
            guard step > last else { return }
            last = step
            callback(Double(step) / 400)
        }
    }

    private struct Format: Equatable {
        let codec, flags, channels, framesPerPacket, bits: UInt32
        let sampleRate: CMTimeScale

        init(_ description: CMFormatDescription) throws {
            guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Audio,
                  let audio = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  (1...8).contains(audio.mChannelsPerFrame), (8_000...192_000).contains(audio.mSampleRate),
                  let rate = CMTimeScale(exactly: audio.mSampleRate) else { throw AudioFileIssue.unsupported }
            // MPEG-4 audio object type 2 is AAC-LC. Some sources omit the
            // optional object flag and only identify the 'aac ' format.
            guard audio.mFormatID == kAudioFormatAppleLossless ||
                  (audio.mFormatID == kAudioFormatMPEG4AAC && (audio.mFormatFlags == 2 || audio.mFormatFlags == 0))
            else { throw AudioFileIssue.unsupported }
            codec = audio.mFormatID
            flags = audio.mFormatFlags
            channels = audio.mChannelsPerFrame
            framesPerPacket = audio.mFramesPerPacket
            bits = audio.mBitsPerChannel
            sampleRate = rate
        }
    }

    private struct Track {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let hint: CMFormatDescription
        let format: Format
        let interval: CMTimeRange

        /// A nil ID is reserved for verifying the new audio-only file.
        static func open(_ url: URL, choosing id: CMPersistentTrackID?) async throws -> Track {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetPreferPreciseDurationAndTimingKey: true,
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            do {
                let protected = try await asset.load(.hasProtectedContent)
                guard !protected, try await asset.load(.isReadable) else { throw AudioFileIssue.unsupported }
                let tracks = try await asset.load(.tracks)
                let audio = tracks.filter { $0.mediaType == .audio }
                let track: AVAssetTrack
                if let id {
                    guard id != 0, let chosen = audio.first(where: { $0.trackID == id }) else {
                        throw AudioFileIssue.noTrack
                    }
                    guard audio.count <= AudioFilePlan.maximumTracks,
                          audio.filter({ $0.trackID == id }).count == 1,
                          tracks.contains(where: { $0.mediaType == .video }) else { throw AudioFileIssue.unsupported }
                    track = chosen
                } else {
                    guard tracks.count == 1, let only = audio.first else { throw AudioFileIssue.verification }
                    track = only
                }
                try Task.checkCancellation()
                let descriptions = try await track.load(.formatDescriptions)
                guard descriptions.count == 1, let hint = descriptions.first else { throw AudioFileIssue.unsupported }
                let format = try Format(hint)
                // A video-only lead-in isn't part of the extracted audio. Do
                // not flatten gaps, repeated edits, time scaling or reversals.
                let full = try await track.load(.timeRange)
                let segments = try await track.load(.segments)
                guard segments.count <= 3 else { throw AudioFileIssue.unsupported }
                let range: CMTimeRange
                if segments.isEmpty {
                    range = full
                } else {
                    let media = segments.filter { !$0.isEmpty }
                    guard media.count == 1, let map = media.first?.timeMapping,
                          map.source.start.isNumeric, map.source.duration == map.target.duration,
                          CMTimeRangeGetIntersection(full, otherRange: map.target) == map.target
                    else { throw AudioFileIssue.unsupported }
                    range = map.target
                }
                guard range.isValid, range.start.isNumeric, range.start >= .zero,
                      range.duration.isNumeric, range.duration > .zero, range.duration.seconds <= 7 * 86_400,
                      CMTimeRangeGetEnd(range).isNumeric else { throw AudioFileIssue.unsupported }
                if id == nil {
                    let duration = try await asset.load(.duration)
                    guard duration == range.duration else { throw AudioFileIssue.verification }
                }
                return Track(asset: asset, track: track, hint: hint, format: format, interval: range)
            } catch {
                try Task.checkCancellation()
                throw (error as? AudioFileIssue) ?? .invalidSource
            }
        }
    }

    private final class Stream {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let expected: Format
        let origin: CMTime

        init(_ track: Track) throws {
            expected = track.format
            origin = track.interval.start
            do { reader = try AVAssetReader(asset: track.asset) }
            catch { throw AudioFileIssue.invalidSource }
            output = AVAssetReaderTrackOutput(track: track.track, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw AudioFileIssue.unsupported }
            reader.add(output)
            // Default range includes the complete track, including any
            // compressed pre-roll samples needed by the first rendered frame.
            guard reader.startReading() else { throw AudioFileIssue.invalidSource }
        }

        func stop() { if reader.status == .reading { reader.cancelReading() } }

        func read() throws -> CMSampleBuffer? {
            try Task.checkCancellation()
            guard let buffer = output.copyNextSampleBuffer() else {
                guard reader.status == .completed else { throw AudioFileIssue.invalidSource }
                return nil
            }
            guard CMSampleBufferDataIsReady(buffer), let description = buffer.formatDescription,
                  try Format(description) == expected,
                  (1...65_536).contains(buffer.numSamples),
                  (1...16_777_216).contains(buffer.totalSampleSize),
                  let data = buffer.dataBuffer, CMBlockBufferGetDataLength(data) == buffer.totalSampleSize,
                  buffer.outputPresentationTimeStamp.isNumeric, buffer.outputDuration.isNumeric,
                  buffer.outputDuration >= .zero,
                  AudioWaveformCache.hasNativeTiming(
                    speed: CMGetAttachment(buffer, key: kCMSampleBufferAttachmentKey_SpeedMultiplier, attachmentModeOut: nil),
                    reverse: CMGetAttachment(buffer, key: kCMSampleBufferAttachmentKey_Reverse, attachmentModeOut: nil)
                  ) else { throw AudioFileIssue.unsupported }
            return buffer
        }
    }

    private static func mux(_ track: Track, to url: URL, meter: Meter) async throws -> Int64 {
        let stream = try Stream(track)
        defer { stream.stop() }
        try Task.checkCancellation()
        guard unused(url) else { throw AudioFileIssue.writeFailed }
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .m4a) }
        catch { throw AudioFileIssue.writeFailed }
        writer.movieTimeScale = track.format.sampleRate
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: track.hint)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw AudioFileIssue.unsupported }
        writer.add(input)
        guard writer.startWriting() else { throw AudioFileIssue.writeFailed }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: track.interval.start)
        var bytes: Int64 = 0
        let clock = ContinuousClock()
        var lastWrite = clock.now
        while true {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw AudioFileIssue.writeFailed }
            guard input.isReadyForMoreMediaData else {
                guard lastWrite.duration(to: clock.now) < .seconds(45) else { throw AudioFileIssue.writeFailed }
                try await Task.sleep(for: .milliseconds(3))
                continue
            }
            let appended = try autoreleasepool {
                guard let buffer = try stream.read() else { return false }
                let length = Int64(buffer.totalSampleSize)
                guard length <= AudioFilePlan.maximumFileBytes - bytes else { throw AudioFileIssue.tooLarge }
                let end = buffer.outputPresentationTimeStamp + buffer.outputDuration
                let elapsed = (end - track.interval.start).seconds / track.interval.duration.seconds
                guard input.append(buffer) else { throw AudioFileIssue.writeFailed }
                bytes += length
                meter.send(min(1, max(0, elapsed)) * 0.59)
                return true
            }
            if !appended { break }
            lastWrite = clock.now
        }
        try Task.checkCancellation()
        guard bytes > 0 else { throw AudioFileIssue.noTrack }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTimeRangeGetEnd(track.interval))
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw AudioFileIssue.writeFailed }
        return bytes
    }

    private struct Packet: Equatable {
        let bytes: Data
        let start: CMTime
        let duration: CMTime
        let audible: Range<CMTime>?
    }

    /// The two readers needn't group packets into identical sample buffers.
    /// Hold only one buffer per reader and one bounded copy of each packet.
    private final class Cursor {
        let stream: Stream
        private var batch: CMSampleBuffer?
        private var index = 0
        private var offset = 0

        init(_ stream: Stream) { self.stream = stream }

        func next() throws -> Packet? {
            if batch == nil {
                batch = try stream.read()
                index = 0
                offset = 0
            }
            guard let sample = batch else { return nil }
            let length = sample.sampleSize(at: index)
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
            guard (1...1_048_576).contains(length), length <= sample.totalSampleSize - offset,
                  let block = sample.dataBuffer,
                  CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == 0,
                  timing.presentationTimeStamp.isNumeric, timing.duration.isNumeric, timing.duration > .zero
            else { throw AudioFileIssue.verification }
            var bytes = Data(count: length)
            let copied = bytes.withUnsafeMutableBytes { (memory: UnsafeMutableRawBufferPointer) -> Bool in
                guard let pointer = memory.baseAddress else { return false }
                return CMBlockBufferCopyDataBytes(block, atOffset: offset, dataLength: length, destination: pointer) == 0
            }
            guard copied else { throw AudioFileIssue.verification }
            index += 1
            offset += length
            if index == sample.numSamples {
                guard offset == sample.totalSampleSize else { throw AudioFileIssue.verification }
                batch = nil
            }
            // Output PTS and duration include the buffer's leading and trailing
            // trim. Intersect each packet with that window, including packets
            // entirely consumed by decoder priming. Keep the untrimmed time too.
            let start = timing.presentationTimeStamp - stream.origin
            let end = start + timing.duration
            let first = sample.outputPresentationTimeStamp - stream.origin
            let last = first + sample.outputDuration
            guard start.isNumeric, end.isNumeric, first.isNumeric, last.isNumeric else {
                throw AudioFileIssue.verification
            }
            let lower = max(start, first), upper = min(end, last)
            return Packet(bytes: bytes, start: start, duration: timing.duration,
                          audible: lower < upper ? lower..<upper : nil)
        }
    }

    private static func compare(_ before: Track, _ after: Track, count: Int64, meter: Meter) throws {
        let source = try Stream(before)
        defer { source.stop() }
        let result = try Stream(after)
        defer { result.stop() }
        let lhs = Cursor(source), rhs = Cursor(result)
        var checked: Int64 = 0
        var sawAudio = false
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                let left = try lhs.next(), right = try rhs.next()
                guard left == right else { throw AudioFileIssue.verification }
                guard let left else { return false }
                checked += Int64(left.bytes.count)
                guard checked <= count else { throw AudioFileIssue.verification }
                if left.audible != nil { sawAudio = true }
                meter.send(0.6 + 0.39 * Double(checked) / Double(count))
                return true
            }
            if !more { break }
        }
        guard checked == count, sawAudio else { throw AudioFileIssue.verification }
    }
}
