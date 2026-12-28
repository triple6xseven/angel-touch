// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

private enum AudioEvidenceIssue: LocalizedError {
    case invalidRange, invalidBeatRange, missingFile, cannotRead, unexpectedPCM

    var errorDescription: String? {
        switch self {
        case .invalidRange:
            return "Choose a valid source range of at most 15 minutes for local audio analysis."
        case .invalidBeatRange:
            return "Choose a valid source range of at most 5 minutes for beat analysis."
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
    private enum Mode: Equatable, Sendable {
        case quarter, beat

        var binSeconds: Double { self == .beat ? 0.02 : 0.25 }
        var maximumDuration: Double { self == .beat ? 300 : 900 }
        var maximumBins: Int { self == .beat ? 15_000 : 3_600 }
        var invalidRange: AudioEvidenceIssue { self == .beat ? .invalidBeatRange : .invalidRange }
    }

    /// Times are seconds relative to the selected source range, not project
    /// position. Each observation is at the center of its actual quarter-second
    /// bin (the last bin may be shorter). Empty bins and absent audio tracks do
    /// not invent silence. Uses the first audio track, not a mix of all tracks.
    static func samples(url: URL, start: Double, duration: Double,
                        progress: MediaScanProgressSink? = nil) async throws -> [HighlightSample] {
        try await analyze(url: url, start: start, duration: duration, mode: .quarter, progress: progress)
    }

    /// The same first-track PCM measurements at a 20ms cadence. At most
    /// 15,000 bins. Unlike the quarter-second scan, a beat bin is emitted only
    /// when actual PCM covers essentially its entire selected time interval.
    /// Missing/gapped or incompatible-format bins remain unknown (omitted).
    /// The final bin may be shorter and uses that actual interval's center.
    static func beatSamples(url: URL, start: Double, duration: Double,
                        progress: MediaScanProgressSink? = nil) async throws -> [HighlightSample] {
        try await analyze(url: url, start: start, duration: duration, mode: .beat, progress: progress)
    }

    private static func analyze(url: URL, start: Double, duration: Double,
                                mode: Mode, progress: MediaScanProgressSink?) async throws -> [HighlightSample] {
        guard start.isFinite, start >= 0, duration.isFinite, duration > 0,
              duration <= mode.maximumDuration, (start + duration).isFinite,
              start + duration > start else { throw mode.invalidRange }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw AudioEvidenceIssue.missingFile
        }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await read(url: url, start: start, duration: duration, mode: mode, progress: progress)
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

    /// Coverage is kept only for beat analysis, separately from the original
    /// sums/counts path. Each intersection is backed by a continuous decoded
    /// PCM buffer and clipped by the actual output trim bounds and cursor.
    private struct Coverage {
        var seconds = 0.0
        var rate = 0.0
        var channels = 0
        var consistent = true
        var hasGap = false

        mutating func include(seconds length: Double, rate: Double, channels: Int) {
            if self.rate == 0 {
                self.rate = rate
                self.channels = channels
            } else if self.rate != rate || self.channels != channels {
                consistent = false
            }
            seconds += length
        }

        func isComplete(length: Double, samples: Int64) -> Bool {
            guard consistent, !hasGap, length > 0, rate > 0, channels > 0, samples > 0,
                  samples % Int64(channels) == 0 else { return false }
            // Permit only sub-sample timestamp/rounding noise (at most half
            // of a PCM sample period and 0.1% of the bin). A real missing PCM
            // frame, a missing part of the track, or a gap cannot be filled
            // with zeroes or counted as a complete energy measurement.
            let tolerance = min(length * 0.001, min(0.00005, 0.5 / rate) + 1e-8)
            guard abs(seconds - length) <= tolerance else { return false }
            // A half-open time window on a sample grid can differ from its
            // exact width in frames by <1 frame at the two boundaries.
            // Compare measured frames as a second check, independently of
            // the decoder-declared timestamp coverage.
            let actualFrames = Double(samples / Int64(channels))
            return abs(actualFrames - length * rate) <= 1 + tolerance * rate + 1e-7
        }
    }

    private static func read(url: URL, start: Double, duration: Double, mode: Mode, progress: MediaScanProgressSink?) async throws -> [HighlightSample] {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let requestedStart = CMTime(seconds: start, preferredTimescale: 600_000)
        let requestedEnd = CMTime(seconds: start + duration, preferredTimescale: 600_000)
        guard requestedStart.isNumeric, requestedEnd.isNumeric, requestedEnd > requestedStart else {
            throw mode.invalidRange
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
        // Some edited containers represent absent sound as empty track
        // segments. If a reader supplies padded PCM for such an interval,
        // it must not turn unavailable source data into measured silence.
        // Query edit mappings only on the new beat path.
        let segments: [AVAssetTrackSegment]
        if mode == .beat {
            segments = try await track.load(.segments)
            guard segments.count <= 30_000 else { throw AudioEvidenceIssue.unexpectedPCM }
            try Task.checkCancellation()
        } else {
            segments = []
        }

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

        // Only scalar bins persist between buffers, never decoded samples.
        // The quarter-second path stays capped at 3,600 sums/counts; beat
        // analysis adds coverage scalars to at most 15,000 bins.
        let binSeconds = mode.binSeconds
        var binCount = Int(ceil(duration / binSeconds))
        if mode == .beat, binCount > 1 {
            // Division by 0.02 is not exact in binary floating point. A
            // nominally aligned interval can otherwise acquire a numerical
            // ghost bin a few ULPs wide. Preserve any genuine partial bin.
            let trailing = duration - Double(binCount - 1) * binSeconds
            if trailing <= max(duration.ulp * 4, binSeconds.ulp * 4) { binCount -= 1 }
        }
        guard binCount > 0, binCount <= mode.maximumBins else { throw mode.invalidRange }
        var energy = [Energy](repeating: Energy(), count: binCount)
        var coverage: [Coverage]? = mode == .beat ? Array(repeating: Coverage(), count: binCount) : nil
        var cursor = rangeStart
        // Known unavailable edges belong to the requested clip but not the
        // audio track. Never treat even a nearly-complete boundary bin as
        // observed if the track explicitly ends/starts within that bin.
        markMissing(from: 0, to: rangeStart, binSeconds: binSeconds, coverage: &coverage)
        markMissing(from: rangeEnd, to: duration, binSeconds: binSeconds, coverage: &coverage)
        if !segments.isEmpty {
            var mapped: [(start: Double, end: Double)] = []
            for segment in segments {
                try Task.checkCancellation()
                let intersection = CMTimeRangeGetIntersection(selected, otherRange: segment.timeMapping.target)
                guard intersection.isValid, intersection.start.isNumeric, intersection.duration.isNumeric,
                      intersection.duration > .zero else { continue }
                let a = max(rangeStart, CMTimeSubtract(intersection.start, requestedStart).seconds)
                let b = min(rangeEnd, CMTimeSubtract(CMTimeRangeGetEnd(intersection), requestedStart).seconds)
                guard a.isFinite, b.isFinite, b > a else { continue }
                if segment.isEmpty {
                    markMissing(from: a, to: b, binSeconds: binSeconds, coverage: &coverage)
                } else {
                    mapped.append((a, b))
                }
            }
            // Detect holes between nonempty edit mappings even if the
            // container omits an explicit empty segment for the gap.
            var mappedEnd = rangeStart
            for interval in mapped.sorted(by: { $0.start < $1.start }) {
                markMissing(from: mappedEnd, to: interval.start, binSeconds: binSeconds, coverage: &coverage)
                mappedEnd = max(mappedEnd, interval.end)
            }
            markMissing(from: mappedEnd, to: rangeEnd, binSeconds: binSeconds, coverage: &coverage)
        }
        let totalSeconds = Int(ceil(duration))
        var meter = MediaBinProgress(title: "Reading audio timeline (seconds)", total: totalSeconds, sink: progress)
        meter.report(0)
        while true {
            try Task.checkCancellation()
            let more = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                try accumulate(sample, origin: requestedStart, rangeStart: rangeStart, rangeEnd: rangeEnd,
                               cursor: &cursor, binSeconds: binSeconds,
                               energy: &energy, coverage: &coverage)
                return true
            }
            guard more else { break }
            meter.report(min(totalSeconds, max(0, Int(cursor.rounded(.down)))))
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? AudioEvidenceIssue.cannotRead }
        // A decoded source may finish before its advertised track range.
        markMissing(from: cursor, to: rangeEnd, binSeconds: binSeconds, coverage: &coverage)
        meter.report(totalSeconds)
        return energy.enumerated().compactMap { index, value in
            guard value.count > 0 else { return nil }
            let left = Double(index) * binSeconds
            let right = min(duration, left + binSeconds)
            guard right > left else { return nil }
            if let coverage, !coverage[index].isComplete(length: right - left, samples: value.count) {
                return nil
            }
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

    /// Mark every intersected bin of an observed hole, including a hole
    /// that straddles a bin boundary. Thus a whole missing PCM frame cannot
    /// pass two individual half-sample coverage tolerances. Exclude only
    /// negligible arithmetic noise at exactly adjoining boundaries.
    private static func markMissing(from start: Double, to end: Double, binSeconds: Double,
                                    coverage: inout [Coverage]?) {
        guard let count = coverage?.count, end - start > 1e-8 else { return }
        let first = max(0, Int(floor(start / binSeconds)))
        let last = min(count, Int(ceil(end / binSeconds)))
        guard first < last else { return }
        for index in first..<last {
            let binStart = Double(index) * binSeconds
            let binEnd = Double(index + 1) * binSeconds
            if min(binEnd, end) - max(binStart, start) > 1e-8 {
                coverage?[index].hasGap = true
            }
        }
    }

    private static func accumulate(_ sample: CMSampleBuffer, origin: CMTime,
                                   rangeStart: Double, rangeEnd: Double, cursor: inout Double,
                                   binSeconds: Double, energy: inout [Energy],
                                   coverage: inout [Coverage]?) throws {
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
        // A definite inter-buffer discontinuity is missing data, not a
        // zero-amplitude section of PCM. Half-sample jitter may arise from
        // rational timestamp rounding; a whole missing sample may not.
        if lower - cursor > min(0.00005, 0.5 / rate) + 1e-8 {
            markMissing(from: cursor, to: lower, binSeconds: binSeconds, coverage: &coverage)
        }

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
                // A bin boundary can bisect a sample period. Track the
                // real continuous time covered by this buffer even when
                // that small intersection selects no sample timestamp.
                if b > a {
                    coverage?[index].include(seconds: b - a, rate: rate, channels: channels)
                }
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
