// SPDX-License-Identifier: MIT
import Foundation
import Darwin
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import CryptoKit
import EditingCore

/// One original track, decoded in native sample order. The caller owns the
/// staging directory, rechecks source identity and removes failed staging.
enum AudioWaveCopy {
    static func write(source: URL, trackID: CMPersistentTrackID, destination: URL,
                      progress: @escaping @Sendable (Double) -> Void) async throws -> Int64 {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await copy(source, trackID: trackID, to: destination, progress: progress)
        }
        do {
            let bytes = try await withTaskCancellationHandler(operation: {
                try await worker.value
            }, onCancel: { worker.cancel() })
            try Task.checkCancellation()
            return bytes
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw (error as? AudioFileIssue) ?? AudioFileIssue.invalidSource
        }
    }

    private typealias Progress = @Sendable (Double) -> Void
    private static let headerBytes: Int64 = 58

    private struct Plan {
        let range: CMTimeRange
        let rate: Int
        let channels: Int
        let frames: Int64
        var stride: Int { channels * 4 }
        var bytes: Int64 { frames * Int64(stride) }

        /// WAVEFORMATEX, WAVE_FORMAT_IEEE_FLOAT. The fact chunk counts
        /// complete audio frames, independent of the number of channels.
        func header() -> Data {
            var data = Data()
            func field<T: FixedWidthInteger>(_ value: T) {
                withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
            }
            data.append(contentsOf: "RIFF".utf8)
            field(UInt32(AudioWaveCopy.headerBytes + bytes - 8))
            data.append(contentsOf: "WAVEfmt ".utf8)
            field(UInt32(18))
            field(UInt16(3))
            field(UInt16(channels))
            field(UInt32(rate))
            field(UInt32(rate * stride))
            field(UInt16(stride))
            field(UInt16(32))
            field(UInt16(0))
            data.append(contentsOf: "fact".utf8)
            field(UInt32(4))
            field(UInt32(frames))
            data.append(contentsOf: "data".utf8)
            field(UInt32(bytes))
            return data
        }
    }

    private static func local(_ url: URL) -> Bool {
        url.isFileURL && ((url.host ?? "").isEmpty || url.host == "localhost") && !url.path.utf8.contains(0)
    }

    private static func copy(_ source: URL, trackID: CMPersistentTrackID, to destination: URL,
                             progress: @escaping Progress) async throws -> Int64 {
        try Task.checkCancellation()
        guard local(source),
              let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.isUbiquitousItem != true
        else { throw AudioFileIssue.invalidSource }
        guard local(destination), destination.pathExtension.lowercased() == "wav" else { throw AudioFileIssue.writeFailed }
        progress(0)
        let asset = AVURLAsset(url: source, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let protected = try await asset.load(.hasProtectedContent)
            guard !protected, try await asset.load(.isReadable) else { throw AudioFileIssue.unsupported }
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard trackID != kCMPersistentTrackID_Invalid, let track = tracks.first(where: { $0.trackID == trackID })
            else { throw AudioFileIssue.noTrack }
            let video = try await asset.loadTracks(withMediaType: .video)
            guard !video.isEmpty, tracks.count <= AudioFilePlan.maximumTracks,
                  tracks.filter({ $0.trackID == trackID }).count == 1 else { throw AudioFileIssue.unsupported }
            let plan = try await makePlan(track)
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            // Omitting rate, count and layout preserves the source format.
            // Check every delivered buffer before accepting any of its bytes.
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw AudioFileIssue.unsupported }
            reader.add(output)
            reader.timeRange = plan.range
            let digest = try await withTaskCancellationHandler(operation: {
                try encode(reader, output: output, plan: plan, to: destination, progress: progress)
            }, onCancel: { reader.cancelReading() })
            try Task.checkCancellation()
            do {
                try verify(destination, plan: plan, digest: digest, progress: progress)
            } catch {
                try Task.checkCancellation()
                throw AudioFileIssue.verification
            }
            try Task.checkCancellation()
            progress(1)
            return plan.bytes
        }, onCancel: { asset.cancelLoading() })
    }

    // Float32 represents all 24-bit signed samples exactly. Reject wider
    // integers, doubles and ambiguous lossless source depths before offering WAV.
    static func supportsFloat(_ stream: AudioStreamBasicDescription) -> Bool {
        if stream.mFormatID == kAudioFormatLinearPCM {
            let floating = stream.mFormatFlags & kAudioFormatFlagIsFloat != 0
            return floating ? stream.mBitsPerChannel == 32 : (1...24).contains(stream.mBitsPerChannel)
        }
        if stream.mFormatID == kAudioFormatAppleLossless {
            // Core Audio's ALAC source-depth flags 1, 2 and 3 mean 16, 20 and 24 bits.
            return (1...3).contains(stream.mFormatFlags)
        }
        return stream.mBitsPerChannel <= 24
    }

    private static func makePlan(_ track: AVAssetTrack) async throws -> Plan {
        let formats = try await track.load(.formatDescriptions)
        guard formats.count == 1, let format = formats.first,
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              stream.mChannelsPerFrame == 1 || stream.mChannelsPerFrame == 2,
              (8_000...192_000).contains(stream.mSampleRate),
              stream.mSampleRate.rounded() == stream.mSampleRate
        else { throw AudioFileIssue.unsupported }
        guard supportsFloat(stream) else { throw AudioFileIssue.unsupported }
        let full = try await track.load(.timeRange)
        guard full.isValid, full.start.isNumeric, full.start >= .zero,
              full.duration.isNumeric, full.duration > .zero, CMTimeRangeGetEnd(full).isNumeric
        else { throw AudioFileIssue.unsupported }
        let segments = try await track.load(.segments)
        guard segments.count <= 30_000 else { throw AudioFileIssue.unsupported }
        // Empty edits can be padded with digital silence by a reader. Strip
        // only an explicit leading offset. Reject interior holes, repeats,
        // stretched segments, timeline discontinuities and missing tails.
        var cursor = full.start
        var first: CMTime?
        var sourceEnd: CMTime?
        for segment in segments {
            try Task.checkCancellation()
            let mapping = segment.timeMapping
            let target = mapping.target
            guard target.isValid, target.start.isNumeric, target.duration.isNumeric,
                  target.duration >= .zero else { throw AudioFileIssue.unsupported }
            let part = CMTimeRangeGetIntersection(full, otherRange: target)
            if !part.isValid || part.duration <= .zero { continue }
            guard part.start == cursor else { throw AudioFileIssue.unsupported }
            cursor = CMTimeRangeGetEnd(part)
            if segment.isEmpty {
                guard first == nil else { throw AudioFileIssue.unsupported }
                continue
            }
            guard mapping.source.isValid, mapping.source.start.isNumeric,
                  mapping.source.duration == target.duration,
                  sourceEnd == nil || sourceEnd == mapping.source.start else { throw AudioFileIssue.unsupported }
            sourceEnd = CMTimeRangeGetEnd(mapping.source)
            if first == nil { first = part.start }
        }
        let end = CMTimeRangeGetEnd(full)
        guard segments.isEmpty || (first != nil && cursor == end) else { throw AudioFileIssue.unsupported }
        let range = CMTimeRange(start: first ?? full.start, end: end)
        let channels = Int(stream.mChannelsPerFrame)
        let frames = (range.duration.seconds * stream.mSampleRate).rounded()
        guard frames.isFinite, frames >= 1 else { throw AudioFileIssue.unsupported }
        guard frames <= Double((AudioFilePlan.maximumFileBytes - headerBytes) / Int64(4 * channels))
        else { throw AudioFileIssue.tooLarge }
        return Plan(range: range, rate: Int(stream.mSampleRate), channels: channels, frames: Int64(frames))
    }

    private static func encode(_ reader: AVAssetReader, output: AVAssetReaderTrackOutput,
                               plan: Plan, to destination: URL, progress: Progress) throws -> SHA256.Digest {
        try Task.checkCancellation()
        let directory = Darwin.open(destination.deletingLastPathComponent().path,
                                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard directory >= 0 else { throw AudioFileIssue.writeFailed }
        defer { Darwin.close(directory) }
        let descriptor = Darwin.openat(directory, destination.lastPathComponent,
                                       O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw AudioFileIssue.writeFailed }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        do { try file.write(contentsOf: plan.header()) } catch { throw AudioFileIssue.writeFailed }
        guard reader.startReading() else { throw AudioFileIssue.unsupported }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var frames: Int64 = 0
        var hash = SHA256()
        var lastReported = 0.0
        var idleBuffers = 0
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                let span = try window(sample, plan: plan, written: frames)
                guard !span.isEmpty else {
                    idleBuffers += 1
                    guard idleBuffers <= 128 else { throw AudioFileIssue.unsupported }
                    return true
                }
                idleBuffers = 0
                try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,
                                               flags: .audioBufferListAssure16ByteAlignment) { list, _ in
                    guard list.count == 1, list[0].mNumberChannels == UInt32(plan.channels),
                          Int(list[0].mDataByteSize) >= span.upperBound * plan.stride,
                          let address = list[0].mData else { throw AudioFileIssue.unsupported }
                    try Task.checkCancellation()
                    let payload = Data(bytes: address.advanced(by: span.lowerBound * plan.stride),
                                       count: span.count * plan.stride)
                    hash.update(data: payload)
                    do { try file.write(contentsOf: payload) } catch { throw AudioFileIssue.writeFailed }
                }
                frames += Int64(span.count)
                return true
            }
            if !more { break }
            let fraction = 0.5 * Double(frames) / Double(plan.frames)
            if fraction - lastReported >= 0.005 {
                lastReported = fraction
                progress(fraction)
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed, frames == plan.frames else { throw AudioFileIssue.unsupported }
        do { try file.synchronize() } catch { throw AudioFileIssue.writeFailed }
        return hash.finalize()
    }

    private static func trim(_ sample: CMSampleBuffer, key: CFString, rate: Double,
                             count: Int) throws -> Int {
        guard let value = CMGetAttachment(sample, key: key, attachmentModeOut: nil) else { return 0 }
        guard let dictionary = value as? NSDictionary else { throw AudioFileIssue.unsupported }
        let time = CMTimeMakeFromDictionary(dictionary as CFDictionary)
        let amount = time.seconds * rate
        guard time.isNumeric, amount.isFinite, amount >= 0, amount.rounded() <= Double(count)
        else { throw AudioFileIssue.unsupported }
        return Int(amount.rounded())
    }

    /// The output timestamp is already adjusted for priming and any container
    /// offset. Use the trim attachments to locate the first byte within the
    /// *raw* buffer. Counting timestamp offsets as trim would discard real audio.
    private static func window(_ sample: CMSampleBuffer, plan: Plan, written: Int64) throws -> Range<Int> {
        let count = CMSampleBufferGetNumSamples(sample)
        let rate = Double(plan.rate)
        // Some readers send a marker after the last audio frame.
        if count == 0, written == plan.frames { return 0..<0 }
        guard CMSampleBufferDataIsReady(sample), count > 0, count <= 1_048_576,
              let format = CMSampleBufferGetFormatDescription(sample),
              let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              pcm.mFormatID == kAudioFormatLinearPCM,
              pcm.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger) == 0,
              plan.channels == 1 || pcm.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              pcm.mBitsPerChannel == 32, pcm.mBytesPerFrame == UInt32(plan.stride),
              pcm.mChannelsPerFrame == UInt32(plan.channels), pcm.mSampleRate == rate
        else { throw AudioFileIssue.unsupported }
        if let speed = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_SpeedMultiplier, attachmentModeOut: nil),
           (speed as? NSNumber)?.doubleValue != 1 { throw AudioFileIssue.unsupported }
        for key in [kCMSampleBufferAttachmentKey_Reverse, kCMSampleBufferAttachmentKey_EmptyMedia,
                    kCMSampleBufferAttachmentKey_PermanentEmptyMedia, kCMSampleBufferAttachmentKey_FillDiscontinuitiesWithSilence] {
            if let value = CMGetAttachment(sample, key: key, attachmentModeOut: nil),
               (value as? NSNumber)?.boolValue != false { throw AudioFileIssue.unsupported }
        }

        // A single timing record proves a uniform sequence within this
        // buffer. A duration sum by itself cannot detect a missing sample.
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        var entries = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 1, arrayToFill: &timing,
                                                      entriesNeededOut: &entries) == noErr,
              entries == 1, timing.duration == CMTime(value: 1, timescale: CMTimeScale(plan.rate))
        else { throw AudioFileIssue.unsupported }
        let lead = try trim(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, rate: rate, count: count)
        let tail = try trim(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, rate: rate, count: count)
        let valid = count - lead - tail
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let length = CMSampleBufferGetOutputDuration(sample)
        guard valid >= 0, length.isNumeric, length >= .zero,
              abs(length.seconds * rate - Double(valid)) < 0.5 else { throw AudioFileIssue.unsupported }
        // A decoder may emit several wholly trimmed priming buffers.
        if valid == 0 { return 0..<0 }
        let relative = (start - plan.range.start).seconds * rate
        guard start.isNumeric, relative.isFinite, relative >= -Double(count),
              relative <= Double(plan.frames + Int64(count)) else { throw AudioFileIssue.unsupported }
        let offset = Int64(relative.rounded())
        let lower = max(0, -offset)
        let upper = min(Int64(valid), plan.frames - offset)
        guard upper > lower else { return 0..<0 }
        guard offset + lower == written, abs(relative + Double(lower) - Double(written)) < 0.5
        else { throw AudioFileIssue.unsupported }
        return (lead + Int(lower))..<(lead + Int(upper))
    }

    /// Reopen with an independent file decoder. Hash all decoded frames in
    /// interleaved channel order, including quiet passages and the final tail.
    private static func verify(_ url: URL, plan: Plan, digest: SHA256.Digest, progress: Progress) throws {
        let properties = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let size = properties.fileSize, Int64(size) == headerBytes + plan.bytes
        else { throw AudioFileIssue.verification }
        let bytes = try FileHandle(forReadingFrom: url)
        defer { try? bytes.close() }
        guard try bytes.read(upToCount: Int(headerBytes)) == plan.header() else { throw AudioFileIssue.verification }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: true)
        guard file.fileFormat.commonFormat == .pcmFormatFloat32, file.length == plan.frames,
              file.fileFormat.sampleRate == Double(plan.rate),
              file.fileFormat.channelCount == UInt32(plan.channels),
              file.processingFormat.sampleRate == Double(plan.rate),
              file.processingFormat.channelCount == UInt32(plan.channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32_768)
        else { throw AudioFileIssue.verification }

        var frames: Int64 = 0
        var hash = SHA256()
        var lastReported = 0.5
        while frames < plan.frames {
            try Task.checkCancellation()
            let amount = AVAudioFrameCount(min(plan.frames - frames, Int64(buffer.frameCapacity)))
            try file.read(into: buffer, frameCount: amount)
            let list = buffer.audioBufferList.pointee
            let bytes = Int(amount) * plan.stride
            guard buffer.frameLength == amount, list.mNumberBuffers == 1,
                  list.mBuffers.mNumberChannels == UInt32(plan.channels),
                  Int(list.mBuffers.mDataByteSize) >= bytes, let address = list.mBuffers.mData
            else { throw AudioFileIssue.verification }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: address, count: bytes))
            frames += Int64(amount)
            let fraction = 0.5 + 0.5 * Double(frames) / Double(plan.frames)
            if frames < plan.frames, fraction - lastReported >= 0.005 {
                lastReported = fraction
                progress(fraction)
            }
        }
        guard file.framePosition == plan.frames, hash.finalize() == digest else { throw AudioFileIssue.verification }
    }
}
