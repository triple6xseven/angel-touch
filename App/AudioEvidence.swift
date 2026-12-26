// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

private enum AudioEvidenceIssue: LocalizedError {
    case invalidRange, missingFile, cannotRead, unexpectedPCM

    var errorDescription: String? {
        switch self {
        case .invalidRange:
            return "Choose a valid source range of at most 15 minutes for local audio analysis."
        case .missingFile:
            return "The original media file is missing or is not local."
        case .cannotRead:
            return "The audio track could not be decoded."
        case .unexpectedPCM:
            return "This audio track does not provide supported continuous mono or stereo PCM samples."
        }
    }
}

/// Measures audio energy in a recorded source, off the UI actor. No audio is
/// stored, uploaded or transcribed. This signal is not an event classifier.
enum AudioEvidence {
    private static let maximumDuration = 900.0
    private static let binSeconds = 0.25

    /// Times are seconds relative to the selected source range, not project
    /// position. Each observation is at the center of its actual quarter-second
    /// bin (the last bin may be shorter). Empty bins and absent audio tracks do
    /// not invent silence. Uses the first audio track, not a mix of all tracks.
    static func samples(url: URL, start: Double, duration: Double) async throws -> [HighlightSample] {
        guard start.isFinite, start >= 0, duration.isFinite, duration > 0,
              duration <= maximumDuration, (start + duration).isFinite,
              start + duration > start else { throw AudioEvidenceIssue.invalidRange }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw AudioEvidenceIssue.missingFile
        }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await read(url: url, start: start, duration: duration)
        }
        let result = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        return result
    }

    private struct Energy {
        var squares: Double = 0
        var count: Int64 = 0
    }

    private static func read(url: URL, start: Double, duration: Double) async throws -> [HighlightSample] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let requestedStart = CMTime(seconds: start, preferredTimescale: 600_000)
        let requestedEnd = CMTime(seconds: start + duration, preferredTimescale: 600_000)
        guard requestedStart.isNumeric, requestedEnd.isNumeric, requestedEnd > requestedStart else {
            throw AudioEvidenceIssue.invalidRange
        }
        let requested = CMTimeRange(start: requestedStart, end: requestedEnd)
        try Task.checkCancellation()
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let trackRange = try await track.load(.timeRange)
        let selected = CMTimeRangeGetIntersection(requested, otherRange: trackRange)
        guard selected.isValid, selected.start.isNumeric, selected.duration.isNumeric,
              selected.duration > .zero else { return [] }
        let rangeStart = max(0, CMTimeSubtract(selected.start, requestedStart).seconds)
        let rangeEnd = min(duration, CMTimeSubtract(CMTimeRangeGetEnd(selected), requestedStart).seconds)
        guard rangeStart.isFinite, rangeEnd.isFinite, rangeEnd > rangeStart else { return [] }

        let reader = try AVAssetReader(asset: asset)
        // Request explicit interleaved little-endian signed 16-bit PCM, keeping
        // the source channel count/sample rate. Validate each decoded buffer's
        // actual format before accessing its bytes.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AudioEvidenceIssue.cannotRead }
        reader.add(output)
        reader.timeRange = selected
        try Task.checkCancellation()
        guard reader.startReading() else { throw reader.error ?? AudioEvidenceIssue.cannotRead }
        defer { if reader.status == .reading { reader.cancelReading() } }

        // At most 3,600 pairs of sum and count (not PCM frames) persist between
        // buffers. autoreleasepool also releases reader-owned sample objects per
        // iteration, rather than holding all samples from a long recording.
        var energy = [Energy](repeating: Energy(), count: Int(ceil(duration / binSeconds)))
        var cursor = rangeStart
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                try accumulate(sample, origin: requestedStart, rangeStart: rangeStart, rangeEnd: rangeEnd,
                               cursor: &cursor, energy: &energy)
                return true
            }
            guard more else { break }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? AudioEvidenceIssue.cannotRead }
        return energy.enumerated().compactMap { index, value in
            guard value.count > 0 else { return nil }
            let left = Double(index) * binSeconds
            let right = min(duration, left + binSeconds)
            guard right > left else { return nil }
            let rms = sqrt(value.squares / Double(value.count)) / 32768.0
            return HighlightSample(time: (left + right) * 0.5, audioRMS: min(1, max(0, rms)))
        }
    }

    /// Convert a time boundary to the first PCM frame ON OR AFTER it. Doing
    /// this once per boundary instead of testing every frame is both faster
    /// and ensures adjoining bins use exactly the same frame index.
    private static func frameIndex(_ boundary: Double, first: Double, rate: Double, count: Int) -> Int {
        let value = (boundary - first) * rate
        if value <= 0 { return 0 }
        if value >= Double(count) { return count }
        // Numerical tolerance < a millionth of a frame avoids rounding an
        // exactly coincident rational-time sample into the adjacent bin.
        return max(0, Int(ceil(value - 1e-7)))
    }

    private static func accumulate(_ sample: CMSampleBuffer, origin: CMTime,
                                   rangeStart: Double, rangeEnd: Double, cursor: inout Double,
                                   energy: inout [Energy]) throws {
        let frames = CMSampleBufferGetNumSamples(sample)
        if frames == 0 { return }
        guard frames > 0, let format = CMSampleBufferGetFormatDescription(sample),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
            throw AudioEvidenceIssue.unexpectedPCM
        }
        let pcm = description.pointee
        let channels = Int(pcm.mChannelsPerFrame)
        let rate = pcm.mSampleRate
        guard pcm.mFormatID == kAudioFormatLinearPCM, channels == 1 || channels == 2,
              rate.isFinite, rate >= 1, rate <= 384_000,
              pcm.mBitsPerChannel == 16, pcm.mBytesPerFrame == UInt32(channels * 2),
              pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsFloat) == 0,
              channels == 1 || pcm.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 else {
            throw AudioEvidenceIssue.unexpectedPCM
        }
        let elementCount = frames.multipliedReportingOverflow(by: channels)
        let bytes = elementCount.partialValue.multipliedReportingOverflow(by: MemoryLayout<Int16>.stride)
        guard !elementCount.overflow, !bytes.overflow else { throw AudioEvidenceIssue.unexpectedPCM }

        // Audio frame timestamps, not the ordinal of the buffer, determine the
        // bin. Subtract CMTime before converting to seconds to preserve precision
        // for clips far from the beginning of a recording.
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let outputPTS = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let outputDuration = CMSampleBufferGetOutputDuration(sample)
        guard pts.isNumeric, outputPTS.isNumeric, outputDuration.isNumeric,
              outputDuration >= .zero else { throw AudioEvidenceIssue.unexpectedPCM }
        var last = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
        guard CMSampleBufferGetSampleTimingInfo(sample, at: frames - 1, timingInfoOut: &last) == 0,
              last.presentationTimeStamp.isNumeric else { throw AudioEvidenceIssue.unexpectedPCM }
        let observedSpan = CMTimeSubtract(last.presentationTimeStamp, pts).seconds
        guard observedSpan.isFinite, abs(observedSpan - Double(frames - 1) / rate) <= 0.5 / rate else {
            throw AudioEvidenceIssue.unexpectedPCM
        }
        let first = CMTimeSubtract(pts, origin).seconds
        let firstOutput = CMTimeSubtract(outputPTS, origin).seconds
        let lastOutput = CMTimeSubtract(outputPTS + outputDuration, origin).seconds
        guard first.isFinite, firstOutput.isFinite, lastOutput.isFinite else { throw AudioEvidenceIssue.unexpectedPCM }
        // Respect decoder trim attachments via the output time range as well
        // as the requested source/track intersection. Frames before the range
        // or precisely at its exclusive end cannot contribute energy.
        let lower = max(rangeStart, first, firstOutput, cursor)
        let upper = min(rangeEnd, first + Double(frames) / rate, lastOutput)
        guard upper > lower else { return }
        let firstBin = max(0, Int(floor(lower / binSeconds)))
        let endBin = min(energy.count, Int(ceil(upper / binSeconds)))
        guard endBin > firstBin else { return }

        try sample.withAudioBufferList(blockBufferMemoryAllocator: nil,
                                      flags: .audioBufferListAssure16ByteAlignment) { list, _ in
            guard list.count == 1 else { throw AudioEvidenceIssue.unexpectedPCM }
            let buffer = list[0]
            guard buffer.mNumberChannels == UInt32(channels), Int(buffer.mDataByteSize) >= bytes.partialValue,
                  let data = buffer.mData else { throw AudioEvidenceIssue.unexpectedPCM }
            // Pointer lifetime is strictly limited to this closure; the 16-byte
            // alignment flag satisfies Int16 access. Never retain decoded PCM.
            let values = data.assumingMemoryBound(to: Int16.self)
            for index in firstBin..<endBin {
                try Task.checkCancellation()
                let a = max(lower, Double(index) * binSeconds)
                let b = min(upper, Double(index + 1) * binSeconds)
                let lo = frameIndex(a, first: first, rate: rate, count: frames)
                let hi = frameIndex(b, first: first, rate: rate, count: frames)
                guard hi > lo else { continue }
                let begin = lo * channels
                let end = hi * channels
                // Aggregate energy across both channels: anti-phase stereo
                // must not cancel as it would when averaging waveform samples.
                var sum: Int64 = 0
                for i in begin..<end {
                    let x = Int64(Int16(littleEndian: values[i]))
                    sum += x * x
                }
                energy[index].squares += Double(sum)
                energy[index].count += Int64(end - begin)
            }
        }
        // Presentation order is guaranteed by decoded track output. Refuse
        // to double-count if a decoder/edited source repeats part of a range.
        cursor = upper
    }
}
