// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// One audio track, on its own sample clock. Identical extraction rules
/// apply to the shelf copy and the independent decoder of the staged output.
struct SoundConversionStream {
    private typealias Issue = SoundConversionPlan.Issue
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private let range: CMTimeRange
    let description: AudioStreamBasicDescription
    let frames: Int64
    var sampleRate: Int { Int(description.mSampleRate) }
    var channels: Int { Int(description.mChannelsPerFrame) }
    var duration: Double { range.duration.seconds }

    static func open(_ url: URL) async throws -> Self {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        return try await withTaskCancellationHandler(operation: {
            let protected = try await asset.load(.hasProtectedContent)
            guard !protected, try await asset.load(.isReadable) else { throw Issue.unsupported }
            let tracks = try await asset.load(.tracks)
            let audio = tracks.filter { $0.mediaType == .audio }
            guard audio.count == 1, let track = audio.first, !tracks.contains(where: { $0.mediaType == .video })
            else { throw Issue.unsupported }
            let descriptions = try await track.load(.formatDescriptions)
            let range = try await track.load(.timeRange)
            guard descriptions.count == 1, let format = descriptions.first,
                  let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  (1...2).contains(stream.mChannelsPerFrame), (8_000...192_000).contains(stream.mSampleRate),
                  stream.mSampleRate.rounded() == stream.mSampleRate, AudioWaveCopy.supportsFloat(stream),
                  range.isValid, range.start.isNumeric, range.start >= .zero,
                  range.duration.isNumeric, range.duration > .zero, range.duration.seconds <= 7 * 86_400,
                  CMTimeRangeGetEnd(range).isNumeric else { throw Issue.unsupported }
            let frames = CMTimeConvertScale(range.duration, timescale: CMTimeScale(stream.mSampleRate),
                                            method: .roundHalfAwayFromZero)
            guard frames.isNumeric, frames.value > 0 else { throw Issue.unsupported }
            // Codec priming is legal. Reject gaps, repeats or a rate edit
            // rather than invent missing samples during a format conversion.
            let segments = try await track.load(.segments)
            guard segments.count <= 30_000 else { throw Issue.unsupported }
            var cursor = range.start
            var previous: CMTime?
            for segment in segments {
                try Task.checkCancellation()
                let mapping = segment.timeMapping
                let part = CMTimeRangeGetIntersection(mapping.target, otherRange: range)
                guard part.isValid, part.duration > .zero else { continue }
                guard !segment.isEmpty, part.start == cursor, mapping.source.isValid,
                      mapping.source.start.isNumeric, mapping.source.duration == mapping.target.duration,
                      previous == nil || mapping.source.start == previous else { throw Issue.unsupported }
                previous = CMTimeRangeGetEnd(mapping.source)
                cursor = CMTimeRangeGetEnd(part)
            }
            guard segments.isEmpty || cursor == CMTimeRangeGetEnd(range) else { throw Issue.unsupported }
            return Self(asset: asset, track: track, range: range, description: stream, frames: frames.value)
        }, onCancel: { asset.cancelLoading() })
    }

    /// The callback owns no sample storage. A decoder block and one reusable
    /// output buffer are sufficient regardless of the total recording length.
    func decode(plan: SoundConversionPlan, progress: (Double) -> Void,
                consume: (UnsafeBufferPointer<Float>) throws -> Void) async throws -> Int64 {
        guard sampleRate == plan.sampleRate, channels == plan.channels, frames == plan.frames
        else { throw Issue.verification }
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Issue.unsupported }
        reader.add(output)
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            guard reader.startReading() else { throw Issue.unsupported }
            defer { if reader.status == .reading { reader.cancelReading() } }
            var written: Int64 = 0
            var idle = 0
            var last = 0.0
            while true {
                try Task.checkCancellation()
                let prior = written
                let more = try autoreleasepool {
                    guard let sample = output.copyNextSampleBuffer() else { return false }
                    let span = try window(sample, plan: plan, written: written)
                    guard !span.isEmpty else { return true }
                    try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,
                                                   flags: .audioBufferListAssure16ByteAlignment) { list, _ in
                        guard list.count == 1, list[0].mNumberChannels == UInt32(channels),
                              Int(list[0].mDataByteSize) >= span.upperBound * channels * MemoryLayout<Float>.size,
                              let data = list[0].mData else { throw Issue.verification }
                        let base = data.assumingMemoryBound(to: Float.self)
                        var first = span.lowerBound
                        while first < span.upperBound {
                            try Task.checkCancellation()
                            let count = min(16_384, span.upperBound - first)
                            let values = UnsafeBufferPointer(start: base.advanced(by: first * channels),
                                                             count: count * channels)
                            // Each consumer checks finite values in its streaming level measurement.
                            try consume(values)
                            first += count
                            written += Int64(count)
                        }
                    }
                    return true
                }
                if !more { break }
                idle = written == prior ? idle + 1 : 0
                guard idle <= 128 else { throw Issue.verification }
                let fraction = Double(written) / Double(frames)
                if fraction - last >= 0.01 {
                    progress(fraction)
                    last = fraction
                }
            }
            // Some readers deliver EOF just before changing status.
            for _ in 0..<200 {
                if reader.status != .reading { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try Task.checkCancellation()
            guard reader.status == .completed, written == frames else { throw Issue.verification }
            return written
        }, onCancel: {
            if reader.status == .reading { reader.cancelReading() }
        })
    }

    private func window(_ sample: CMSampleBuffer, plan: SoundConversionPlan, written: Int64) throws -> Range<Int> {
        let count = CMSampleBufferGetNumSamples(sample)
        if count == 0, written == frames { return 0..<0 }
        guard CMSampleBufferDataIsReady(sample), (1...1_048_576).contains(count),
              let format = CMSampleBufferGetFormatDescription(sample),
              let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              pcm.mFormatID == kAudioFormatLinearPCM,
              pcm.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsSignedInteger) == 0,
              channels == 1 || pcm.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              pcm.mBitsPerChannel == 32, pcm.mBytesPerFrame == UInt32(channels * 4),
              pcm.mSampleRate == Double(sampleRate), pcm.mChannelsPerFrame == UInt32(channels)
        else { throw Issue.verification }
        if let speed = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_SpeedMultiplier, attachmentModeOut: nil),
           (speed as? NSNumber)?.doubleValue != 1 { throw Issue.verification }
        for key in [kCMSampleBufferAttachmentKey_Reverse, kCMSampleBufferAttachmentKey_EmptyMedia,
                    kCMSampleBufferAttachmentKey_PermanentEmptyMedia,
                    kCMSampleBufferAttachmentKey_FillDiscontinuitiesWithSilence] {
            if let value = CMGetAttachment(sample, key: key, attachmentModeOut: nil),
               (value as? NSNumber)?.boolValue != false { throw Issue.verification }
        }
        let rate = Double(sampleRate)
        func trim(_ key: CFString) throws -> Int {
            guard let value = CMGetAttachment(sample, key: key, attachmentModeOut: nil) else { return 0 }
            guard let dictionary = value as? NSDictionary else { throw Issue.verification }
            let time = CMTimeMakeFromDictionary(dictionary as CFDictionary)
            let amount = time.seconds * rate
            guard time.isNumeric, amount.isFinite, amount >= 0, amount.rounded() <= Double(count)
            else { throw Issue.verification }
            return Int(amount.rounded())
        }
        let lead = try trim(kCMSampleBufferAttachmentKey_TrimDurationAtStart)
        let tail = try trim(kCMSampleBufferAttachmentKey_TrimDurationAtEnd)
        let length = CMSampleBufferGetOutputDuration(sample)
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        guard length.isNumeric, length >= .zero, abs(length.seconds * rate - Double(count - lead - tail)) < 0.5
        else { throw Issue.verification }
        return try plan.window(outputStart: (start - range.start).seconds * rate, rawFrames: count,
                               trimStart: lead, trimEnd: tail, written: written)
    }
}
