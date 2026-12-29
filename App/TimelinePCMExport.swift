// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import EditingCore

/// Streaming, sample-exact audio-only encoder for time-stretched native mixes.
/// No video encoding, complete PCM array, or second AAC encode. Never move
/// authored audio earlier to compensate for an encoder's priming delay.
enum TimelinePCMExport {
    struct TimingError: LocalizedError {
        var detail: String
        var errorDescription: String? { "Timeline PCM: " + detail }
    }

    static let rate: Int32 = 48_000
    static let pcm: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]
    static let aac: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
        AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
    ]

    static func index(_ time: CMTime) throws -> Int64 {
        guard time.isNumeric, time.epoch == 0 else { throw TimingError(detail: "Invalid timestamp.") }
        let converted = CMTimeConvertScale(time, timescale: rate, method: .roundHalfAwayFromZero)
        guard converted.isNumeric, converted.epoch == 0 else { throw TimingError(detail: "Invalid sample clock.") }
        return converted.value
    }

    /// The mixed decoder already returns output-rate PCM. Its raw sample
    /// timestamps and effective output range must agree with the byte layout.
    /// Create a fresh reference to only the valid PCM, without trim attachments.
    /// An actual overlap or an unexplained hole is not hidden by retiming.
    static func normalized(_ source: CMSampleBuffer, timelineEnd: Int64,
                           previousEnd: Int64?) throws -> (CMSampleBuffer, PCMWindow)? {
        guard CMSampleBufferDataIsReady(source),
              let format = CMSampleBufferGetFormatDescription(source),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format),
              let block = CMSampleBufferGetDataBuffer(source) else { throw TimingError(detail: "Missing PCM.") }
        let f = asbd.pointee, count = CMSampleBufferGetNumSamples(source)
        guard f.mSampleRate == Double(rate), f.mFormatID == kAudioFormatLinearPCM,
              f.mChannelsPerFrame == 2, f.mBitsPerChannel == 16, f.mBytesPerFrame == 4,
              f.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              f.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0,
              count > 0, count <= Int(rate)*4, CMBlockBufferGetDataLength(block) == count*4 else {
            throw TimingError(detail: "Unsupported PCM sample layout.")
        }
        let raw = try index(CMSampleBufferGetPresentationTimeStamp(source))
        let start = CMSampleBufferGetOutputPresentationTimeStamp(source)
        let duration = CMSampleBufferGetOutputDuration(source)
        let low = try index(start), high = try index(start + duration)
        let (rawEnd, overflow) = raw.addingReportingOverflow(Int64(count))
        let rawDuration = try index(CMSampleBufferGetDuration(source))
        guard !overflow, rawDuration == Int64(count), low >= raw, high <= rawEnd, high >= low,
              duration.isNumeric, duration >= .zero else {
            throw TimingError(detail: "Raw \(raw)+\(count), raw duration \(rawDuration), effective \(low)..<\(high), previous \(String(describing: previousEnd)), end \(timelineEnd).")
        }
        // A fully trimmed buffer carries no presentation samples.
        if duration == .zero { return nil }
        if high <= 0 || low >= timelineEnd { return nil } // only outside the half-open timeline
        guard let span = PCMWindow.clip(rawStart: raw, rawCount: count, effectiveStart: low,
                                       effectiveEnd: high, timelineEnd: timelineEnd, previousEnd: previousEnd) else {
            throw TimingError(detail: "Overlap: raw \(raw)+\(count), effective \(low)..<\(high), previous \(String(describing: previousEnd)), end \(timelineEnd).")
        }
        var slice: CMBlockBuffer?
        let status = CMBlockBufferCreateContiguous(allocator: kCFAllocatorDefault,
            sourceBuffer: block, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: span.offset*4, dataLength: span.count*4, flags: 0, blockBufferOut: &slice)
        guard status == noErr, let slice else { throw TimingError(detail: "PCM slice failed (\(status)).") }
        let output = try makeBuffer(block: slice, format: format, start: span.start, count: span.count)
        return (output, span)
    }

    private static func makeBuffer(block: CMBlockBuffer, format: CMFormatDescription,
                                   start: Int64, count: Int) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: rate),
            presentationTimeStamp: CMTime(value: start, timescale: rate), decodeTimeStamp: .invalid)
        var size = 4
        var output: CMSampleBuffer?
        let result = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: count, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &output)
        guard result == noErr, let output else { throw TimingError(detail: "PCM timing construction failed (\(result)).") }
        return output
    }

    /// Explicit silence only for intervals proven not to contain source
    /// media. One 4096-frame buffer at most, including trailing silence.
    static func silence(format: CMFormatDescription, start: Int64, end: Int64)
        throws -> (CMSampleBuffer, Int64) {
        guard start >= 0, end > start else { throw TimingError(detail: "Invalid silence range.") }
        let count = Int(min(4096, end-start))
        var block: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
            memoryBlock: nil, blockLength: count*4, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: count*4,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard status == noErr, let block,
              CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: count*4) == noErr else {
            throw TimingError(detail: "Could not create timeline silence.")
        }
        return (try makeBuffer(block: block, format: format, start: start, count: count), start+Int64(count))
    }

    static func expectedRanges(tracks: [AVAssetTrack], timelineEnd end: Int64) throws -> [Range<Int64>] {
        var expected: [Range<Int64>] = []
        for track in tracks {
            guard let track = track as? AVCompositionTrack else { throw TimingError(detail: "Expected composed audio.") }
            for segment in track.segments where !segment.isEmpty {
                let range = segment.timeMapping.target
                let low = max(0, try index(range.start)), high = min(end, try index(CMTimeRangeGetEnd(range)))
                if high > low { expected.append(low..<high) }
            }
        }
        return expected
    }

    static func requireNoMissingSource(_ gap: Range<Int64>, expected: [Range<Int64>]) throws {
        guard !gap.isEmpty else { return }
        guard !expected.contains(where: { max(gap.lowerBound, $0.lowerBound) < min(gap.upperBound, $0.upperBound) }) else {
            throw TimingError(detail: "Decoded audio is missing from \(gap.lowerBound)..<\(gap.upperBound).")
        }
    }

    /// Recover only real source samples from an independently isolated
    /// unity-rate terminal lane. Keep its absolute timing and original mix
    /// parameters. Never invent active audio or conceal an interior hole.
    static func recoverUnitySuffix(tracks: [AVAssetTrack], mix: AVAudioMix?,
                                  start: Int64, end: Int64) async throws -> [CMSampleBuffer] {
        guard start>0,end>start,end-start<=PCMTerminalRecovery.maximumFrames else {throw TimingError(detail:"Terminal PCM range is not bounded.")}
        let suffix = start..<end
        let expected = try expectedRanges(tracks: tracks, timelineEnd: end)
        var matches: [(AVCompositionTrack, AVCompositionTrackSegment)] = []
        for track in tracks {
            guard let lane = track as? AVCompositionTrack else { throw TimingError(detail: "Expected composed audio.") }
            for segment in lane.segments where !segment.isEmpty {
                let t = segment.timeMapping.target
                let low = try index(t.start), high = try index(CMTimeRangeGetEnd(t))
                if max(start,low) < min(end,high) { matches.append((lane,segment)) }
            }
        }
        guard matches.count == 1, let (lane,segment) = matches.first,
              lane.segments.filter({ !$0.isEmpty }).count == 1,
              let sourceURL = segment.sourceURL, sourceURL.isFileURL else {
            throw TimingError(detail: "Cannot isolate missing audio \(start)..<\(end).")
        }
        let map = segment.timeMapping
        guard CMTimeCompare(map.source.duration,map.target.duration) == 0,
              CMTimeCompare(map.target.start,CMTime(value:try index(map.target.start),timescale:rate)) == 0,
              CMTimeCompare(map.source.start,CMTime(value:try index(map.source.start),timescale:rate)) == 0 else {
            throw TimingError(detail: "Terminal source is not exact unity-rate PCM.")
        }
        let targetLow = try index(map.target.start), targetHigh = try index(CMTimeRangeGetEnd(map.target))
        let sourceLow = try index(map.source.start), sourceHigh = try index(CMTimeRangeGetEnd(map.source))
        guard targetHigh == end,
              PCMTerminalRecovery.eligible(suffix:suffix,expected:expected,
                   source:sourceLow..<sourceHigh,target:targetLow..<targetHigh) else {
            throw TimingError(detail: "Terminal source coverage is not eligible.")
        }
        let source = AVURLAsset(url:sourceURL,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        guard let sourceTrack = try await source.loadTracks(withMediaType:.audio).first(where:{$0.trackID==segment.sourceTrackID}) else {
            throw TimingError(detail: "Terminal source track unavailable.")
        }
        // The isolated native composition retains the same track ID and
        // time range, so the authored gain/fade automations remain exact.
        let isolated = AVMutableComposition()
        guard let isolatedLane = isolated.addMutableTrack(withMediaType:.audio,preferredTrackID:lane.trackID),
              isolatedLane.trackID == lane.trackID else {throw TimingError(detail:"Cannot create terminal lane.")}
        try isolatedLane.insertTimeRange(map.source,of:sourceTrack,at:map.target.start)
        let actual = isolatedLane.segments.filter{ !$0.isEmpty }
        guard actual.count == 1,let copied=actual.first,
              CMTimeCompare(copied.timeMapping.source.start,map.source.start)==0,
              CMTimeCompare(copied.timeMapping.source.duration,map.source.duration)==0,
              CMTimeCompare(copied.timeMapping.target.start,map.target.start)==0,
              CMTimeCompare(copied.timeMapping.target.duration,map.target.duration)==0 else {
            throw TimingError(detail:"Terminal lane changed its source mapping.")
        }
        let isolatedMix = AVMutableAudioMix()
        isolatedMix.inputParameters = mix?.inputParameters.filter{$0.trackID==lane.trackID} ?? []
        guard isolatedMix.inputParameters.count <= 1 else {throw TimingError(detail:"Ambiguous terminal audio mix.")}
        let read = try AVAssetReader(asset:isolated)
        read.timeRange = CMTimeRange(start:CMTime(value:start,timescale:rate),
                                     duration:CMTime(value:end-start,timescale:rate))
        let output = AVAssetReaderAudioMixOutput(audioTracks:[isolatedLane],audioSettings:pcm)
        output.audioMix = isolatedMix.inputParameters.isEmpty ? nil : isolatedMix
        output.alwaysCopiesSampleData=false
        guard read.canAdd(output) else {throw TimingError(detail:"Cannot read isolated terminal audio.")}
        read.add(output)
        guard read.startReading() else {throw read.error ?? TimingError(detail:"Terminal PCM reader failed.")}
        defer {if read.status == .reading {read.cancelReading()};withExtendedLifetime(source) {}}
        var buffers: [CMSampleBuffer] = []
        var cursor=start
        while let sample=autoreleasepool(invoking:{output.copyNextSampleBuffer()}) {
            try Task.checkCancellation()
            if let (buffer,span)=try normalized(sample,timelineEnd:end,previousEnd:cursor) {
                guard span.start==cursor,span.end<=end,buffers.count<16 else {
                    throw TimingError(detail:"Isolated terminal source contains a hole or duplicate.")
                }
                buffers.append(buffer);cursor=span.end
            }
        }
        let deadline=ProcessInfo.processInfo.systemUptime+2
        while read.status == .reading {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime<deadline else {throw TimingError(detail:"Terminal PCM reader stalled.")}
            try await Task.sleep(nanoseconds:5_000_000)
        }
        guard read.status == .completed,cursor==end,!buffers.isEmpty else {
            throw read.error ?? TimingError(detail:"Isolated terminal source incomplete: \(cursor)..<\(end).")
        }
        return buffers
    }

    private struct Job: @unchecked Sendable {
        let asset: AVAsset
        let mix: AVAudioMix?
        let pitch: AVAudioTimePitchAlgorithm
        let duration: CMTime
        let destination: URL
    }

    @MainActor
    static func audio(asset: AVAsset, mix: AVAudioMix?, pitch: AVAudioTimePitchAlgorithm,
                      duration: CMTime, to destination: URL) async throws {
        let job = Job(asset: asset, mix: mix, pitch: pitch, duration: duration, destination: destination)
        let worker = Task.detached(priority: .userInitiated) { try await encode(job) }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func encode(_ job: Job) async throws {
        try Task.checkCancellation()
        let end = try index(job.duration)
        guard end > 0 else { throw TimingError(detail: "Invalid duration.") }
        let tracks = try await job.asset.loadTracks(withMediaType: .audio)
        let expected = try expectedRanges(tracks: tracks, timelineEnd: end)
        guard !expected.isEmpty else { throw QuickOutputIssue.noAudio }
        let reader = try AVAssetReader(asset: job.asset)
        // Do not constrain the native time-stretcher's input with timeRange.
        // On the exact same five-second graph, the independent full reader
        // returned the final 990 Hz marker while the bounded reader ended
        // 626–647 samples early. PCMWindow applies the requested half-open
        // output range after decode; authored source gaps remain errors.
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcm)
        output.audioMix = job.mix; output.audioTimePitchAlgorithm = job.pitch
        output.alwaysCopiesSampleData = false
        let writer = try AVAssetWriter(outputURL: job.destination, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(output), writer.canApply(outputSettings: aac, forMediaType: .audio),
              writer.canAdd(input) else { throw TimingError(detail: "Cannot configure audio-only encoder.") }
        reader.add(output); writer.add(input)
        var finished = false
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if !finished, writer.status == .writing { writer.cancelWriting() }
        }
        guard writer.startWriting() else { throw writer.error ?? TimingError(detail: "Writer start failed.") }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else { throw reader.error ?? TimingError(detail: "Reader start failed.") }
        var previous: Int64? = nil
        var lastFormat: CMFormatDescription?
        var lastProgress = ProcessInfo.processInfo.systemUptime
        func fillGap(to gapEnd: Int64, format: CMFormatDescription) async throws {
            var start = previous ?? 0
            guard start <= gapEnd else { throw TimingError(detail: "Reversed audio gap.") }
            try requireNoMissingSource(start..<gapEnd, expected: expected)
            while start < gapEnd {
                try Task.checkCancellation()
                guard writer.status == .writing else { throw writer.error ?? TimingError(detail: "Writer stopped during silence.") }
                if !input.isReadyForMoreMediaData {
                    guard ProcessInfo.processInfo.systemUptime-lastProgress < 30 else { throw TimingError(detail: "Silence encoder stalled.") }
                    try await Task.sleep(nanoseconds: 5_000_000)
                    continue
                }
                let (buffer, next) = try silence(format: format, start: start, end: gapEnd)
                guard input.append(buffer) else { throw writer.error ?? TimingError(detail: "Silence append failed.") }
                start = next; previous = next; lastProgress = ProcessInfo.processInfo.systemUptime
                await Task.yield()
            }
        }
        while true {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? TimingError(detail: "Writer stopped.") }
            if !input.isReadyForMoreMediaData {
                guard ProcessInfo.processInfo.systemUptime - lastProgress < 30 else { throw TimingError(detail: "Encoder stalled.") }
                try await Task.sleep(nanoseconds: 5_000_000)
                continue
            }
            guard let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) else { break }
            if let (buffer, span) = try normalized(sample, timelineEnd: end, previousEnd: previous) {
                guard let format = CMSampleBufferGetFormatDescription(buffer) else { throw TimingError(detail: "No output PCM format.") }
                try await fillGap(to: span.start, format: format)
                // A silence append can consume the available writer capacity.
                while !input.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    guard writer.status == .writing, ProcessInfo.processInfo.systemUptime-lastProgress < 30 else {
                        throw writer.error ?? TimingError(detail: "Audio append stalled.")
                    }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                guard input.append(buffer) else { throw writer.error ?? TimingError(detail: "PCM append failed.") }
                previous = span.end; lastFormat = format
            }
            lastProgress = ProcessInfo.processInfo.systemUptime
            await Task.yield()
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while reader.status == .reading {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw TimingError(detail: "Reader stalled at EOF.") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard reader.status == .completed, previous != nil, let lastFormat else { throw reader.error ?? TimingError(detail: "Incomplete PCM.") }
        if let prior=previous,prior<end,
           expected.contains(where:{max(prior,$0.lowerBound)<min(end,$0.upperBound)}) {
            let tail=try await recoverUnitySuffix(tracks:tracks,mix:job.mix,start:prior,end:end)
            for buffer in tail {
                while !input.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    guard writer.status == .writing,ProcessInfo.processInfo.systemUptime-lastProgress<30 else {
                        throw TimingError(detail:"Terminal audio append stalled.")
                    }
                    try await Task.sleep(nanoseconds:5_000_000)
                }
                guard input.append(buffer) else {throw writer.error ?? TimingError(detail:"Terminal audio append failed.")}
                previous=try index(CMSampleBufferGetOutputPresentationTimeStamp(buffer)+CMSampleBufferGetOutputDuration(buffer))
                lastProgress=ProcessInfo.processInfo.systemUptime
            }
        }
        try await fillGap(to: end, format: lastFormat)
        input.markAsFinished()
        writer.endSession(atSourceTime: job.duration)
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? TimingError(detail: "Audio writer did not finish.") }
        finished = true
    }
}
