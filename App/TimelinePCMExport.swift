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

    /// Distinguish proven source loss from format, writer or cancellation
    /// failures. Only these cases may request a fresh source-clock graph.
    struct MissingSourceCoverage: LocalizedError {
        let detail: String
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
            throw MissingSourceCoverage(detail: "Decoded audio is missing from \(gap.lowerBound)..<\(gap.upperBound).")
        }
    }

    /// Recover only real source samples from an independently decoded
    /// unity-rate terminal lane. Keep its absolute timing and proven constant mix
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
        #if DEBUG
        // Actual failed export read, not a reconstruction from the probe.
        // Synthetic fixture only; no file names, URLs or operator media.
        if ProcessInfo.processInfo.arguments.contains("--angel-speed-smoke") {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("Angel-scaled-recovery-attempts.json")
            var rows = ((try? Data(contentsOf: path)).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]]
            }) ?? []
            if rows.count < 64 {
                func clock(_ t: CMTime) -> [String: Int64] { ["value": t.value, "timescale": Int64(t.timescale)] }
                rows.append(["start48": start, "end48": end, "sourceStart": clock(map.source.start),
                             "sourceDuration": clock(map.source.duration), "targetStart": clock(map.target.start),
                             "targetDuration": clock(map.target.duration), "track": Int(lane.trackID)])
                if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: path, options: .atomic)
                }
            }
        }
        #endif
        guard CMTimeCompare(map.source.duration,map.target.duration) == 0 else {
            throw MissingSourceCoverage(detail: "A scaled terminal source lost active PCM.")
        }
        guard CMTimeCompare(map.target.start,CMTime(value:try index(map.target.start),timescale:rate)) == 0,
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
        // A second bounded mixed composition returned valid timestamps but
        // all-zero samples on Build 226. Decode the actual source track instead,
        // with bounded decoder preroll, then map only the proven sample window
        // to the output clock. No silent fallback or repeated active samples.
        guard let sourceWindow = PCMTerminalRecovery.sourceWindow(
            suffix: suffix, source: sourceLow..<sourceHigh, target: targetLow..<targetHigh)
        else { throw TimingError(detail: "Cannot map terminal source window.") }
        let parameters = mix?.inputParameters.filter { $0.trackID == lane.trackID } ?? []
        guard parameters.count <= 1, parameters.first?.audioTapProcessor == nil else {
            throw TimingError(detail: "Unsupported terminal audio mix.")
        }
        let gain: Float
        if let parameter = parameters.first {
            var first: Float = 0, last: Float = 0
            var range = CMTimeRange(start: .zero, duration: .zero)
            let query = CMTime(value: start, timescale: rate)
            // setVolume installs a constant ramp. Do not guess its value if
            // the effective interval is unavailable or spans a changing fade.
            guard parameter.getVolumeRamp(for: query, startVolume: &first,
                    endVolume: &last, timeRange: &range),
                  first.isFinite, first == last, (0...1).contains(first),
                  range.isValid, range.start.isNumeric, range.start <= query,
                  CMTimeRangeGetEnd(range) >= CMTime(value: end, timescale: rate)
            else { throw TimingError(detail: "Unproven constant terminal source gain.") }
            gain = first
        } else { gain = 1 }
        let read = try AVAssetReader(asset: source)
        let preroll = max(0, sourceWindow.lowerBound - 8192)
        read.timeRange = CMTimeRange(start: CMTime(value: preroll, timescale: rate),
                     end: CMTime(value: sourceWindow.upperBound, timescale: rate))
        let output = AVAssetReaderTrackOutput(track: sourceTrack, outputSettings: pcm)
        output.alwaysCopiesSampleData = false
        guard read.canAdd(output) else { throw TimingError(detail: "Cannot decode terminal source track.") }
        read.add(output)
        guard read.startReading() else { throw read.error ?? TimingError(detail: "Terminal source reader failed.") }
        defer { if read.status == .reading { read.cancelReading() }; withExtendedLifetime(source) {} }
        var buffers: [CMSampleBuffer] = []
        var cursor = sourceWindow.lowerBound
        var decodedFormat: CMFormatDescription?
        #if DEBUG
        let isSyntheticSpeedTest = ProcessInfo.processInfo.arguments.contains("--angel-speed-smoke")
        var observed: [[String: Int64]] = []
        #endif
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            #if DEBUG
            if isSyntheticSpeedTest, observed.count < 64 {
                let t = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                let d = CMSampleBufferGetOutputDuration(sample)
                observed.append(["start": (try? index(t)) ?? -1, "end": (try? index(t + d)) ?? -1,
                                 "count": Int64(CMSampleBufferGetNumSamples(sample))])
            }
            #endif
            guard let (buffer,span) = try normalized(sample, timelineEnd: sourceWindow.upperBound, previousEnd: nil) else { continue }
            decodedFormat = CMSampleBufferGetFormatDescription(buffer)
            if span.end <= sourceWindow.lowerBound { continue }
            let low = max(span.start, sourceWindow.lowerBound)
            guard low == cursor, span.end <= sourceWindow.upperBound,
                  buffers.count < 16,
                  let block = CMSampleBufferGetDataBuffer(buffer),
                  let format = CMSampleBufferGetFormatDescription(buffer)
            else { throw TimingError(detail: "Direct terminal source contains a hole or duplicate.") }
            let count = Int(span.end - low), byteCount = count * 4
            var values = [Int16](repeating: 0, count: count * 2)
            let copied = values.withUnsafeMutableBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferCopyDataBytes(block, atOffset: Int(low-span.start)*4,
                            dataLength: byteCount, destination: address)
            }
            guard copied == noErr else { throw TimingError(detail: "Cannot copy terminal source bytes.") }
            for i in values.indices {
                let v = Float(Int16(littleEndian: values[i])) * gain
                values[i] = Int16(clamping: Int(v.rounded())).littleEndian
            }
            var destination: CMBlockBuffer?
            let allocated = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                memoryBlock: nil, blockLength: byteCount, blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil, offsetToData: 0, dataLength: byteCount,
                flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &destination)
            guard allocated == noErr, let destination else { throw TimingError(detail: "Cannot allocate terminal source PCM.") }
            let written = values.withUnsafeBytes { raw -> OSStatus in
                guard let address = raw.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with: address, blockBuffer: destination,
                             offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard written == noErr else { throw TimingError(detail: "Cannot write terminal source PCM.") }
            let presentation = start + (low-sourceWindow.lowerBound)
            buffers.append(try makeBuffer(block: destination, format: format,
                                          start: presentation, count: count))
            cursor = span.end
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while read.status == .reading {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw TimingError(detail: "Terminal PCM reader stalled.") }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard read.status == .completed, cursor == sourceWindow.upperBound, !buffers.isEmpty else {
            #if DEBUG
            if isSyntheticSpeedTest {
                let diagnostic: [String: Any] = ["schema": "DIRECT_RECOVERY_PHASE_V1", "sourceStart": sourceWindow.lowerBound,
                    "sourceEnd": sourceWindow.upperBound, "preroll": preroll, "cursor": cursor,
                    "status": read.status.rawValue, "observed": observed]
                if let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("Angel-terminal-recovery-phase.json"), options: .atomic)
                }
            }
            #endif
            // The native reader can end short when it resamples 16 kHz PCM.
            // Only recover a wholly missing suffix from the exact uncompressed
            // mono source, anchored to its native frame grid and physical EOF.
            // A partial direct recovery, ambiguous track or other format stays
            // an error rather than splicing unverified samples.
            if read.status == .completed, cursor == sourceWindow.lowerBound, buffers.isEmpty,
               let format = decodedFormat,
               let values = try await nativeMonoSuffix(url: sourceURL, track: sourceTrack,
                                                       window: sourceWindow) {
                var samples: [Int16] = []
                samples.reserveCapacity(values.count * 2)
                for value in values {
                    let scaled = Int16(clamping: Int((value * gain * 32_768).rounded())).littleEndian
                    samples.append(scaled); samples.append(scaled)
                }
                let bytes = samples.count * MemoryLayout<Int16>.size
                var block: CMBlockBuffer?
                guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                    memoryBlock: nil, blockLength: bytes, blockAllocator: kCFAllocatorDefault,
                    customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                    flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
                    let block,
                    samples.withUnsafeBytes({ raw in
                        guard let base = raw.baseAddress else { return OSStatus(-1) }
                        return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                            offsetIntoDestination: 0, dataLength: bytes)
                    }) == noErr else { throw TimingError(detail: "Cannot write native terminal PCM.") }
                return [try makeBuffer(block: block, format: format, start: start, count: values.count)]
            }
            throw read.error ?? TimingError(detail: "Direct terminal source incomplete: \(cursor)..<\(sourceWindow.upperBound).")
        }
        return buffers
    }

    /// One deliberately narrow fallback supported by the native probes: a
    /// zero-origin, 16-bit mono 16 kHz PCM WAV file, ending at its physical EOF.
    /// The input starts on the integer 3:1 sample grid. Normal converter
    /// priming must emit exactly three output frames per real input frame.
    /// No inferred phase, resampled seek, silence, or repeated samples.
    static func nativeMonoSuffix(url: URL, track: AVAssetTrack,
                                 window: Range<Int64>) async throws -> [Float]? {
        guard url.isFileURL, url.pathExtension.lowercased() == "wav",
              window.lowerBound >= 0, !window.isEmpty,
              window.count <= Int(PCMTerminalRecovery.maximumFrames) else { return nil }
        let trackRange = try await track.load(.timeRange)
        guard trackRange.isValid, trackRange.start.isNumeric, trackRange.duration.isNumeric,
              CMTimeCompare(trackRange.start, .zero) == 0,
              CMTimeCompare(CMTimeRangeGetEnd(trackRange),
                            CMTime(value: window.upperBound, timescale: rate)) == 0,
              window.upperBound.isMultiple(of: 3) else { return nil }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let sourceTracks = try await asset.loadTracks(withMediaType: .audio)
        guard sourceTracks.count == 1, sourceTracks.first?.trackID == track.trackID else { return nil }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let native = file.fileFormat.streamDescription.pointee
        let inputFormat = file.processingFormat
        guard native.mFormatID == kAudioFormatLinearPCM, native.mSampleRate == 16_000,
              native.mChannelsPerFrame == 1, native.mBitsPerChannel == 16,
              native.mBytesPerFrame == 2, native.mFramesPerPacket == 1,
              native.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              native.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian) == 0,
              inputFormat.sampleRate == 16_000, inputFormat.channelCount == 1,
              file.length == window.upperBound / 3 else { return nil }
        let count = Int(min(file.length, 4096))
        guard count > 0 else { return nil }
        let first = file.length - Int64(count)
        let firstOutput = first * 3
        guard firstOutput <= window.lowerBound,
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)),
              let destination = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                              channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: destination) else { return nil }
        file.framePosition = first
        try file.read(into: input, frameCount: AVAudioFrameCount(count))
        guard Int(input.frameLength) == count, file.framePosition == file.length,
              let plane = input.floatChannelData?[0] else { return nil }
        converter.primeMethod = .normal
        var consumed = 0, converted: [Float] = []
        converted.reserveCapacity(count * 3)
        var finished = false
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: 4096) else { return nil }
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, ioStatus in
                let take = min(Int(requested), count - consumed)
                guard take > 0 else { ioStatus.pointee = .endOfStream; return nil }
                guard let chunk = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(take)),
                      let target = chunk.floatChannelData?[0] else { ioStatus.pointee = .noDataNow; return nil }
                target.update(from: plane.advanced(by: consumed), count: take)
                chunk.frameLength = AVAudioFrameCount(take)
                consumed += take
                ioStatus.pointee = .haveData
                return chunk
            }
            if let error { throw error }
            guard status != .error, let samples = output.floatChannelData?[0],
                  converted.count + Int(output.frameLength) <= count * 3 else { return nil }
            converted.append(contentsOf: UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
            if status == .endOfStream { finished = true; break }
        }
        guard finished, consumed == count, converted.count == count * 3,
              converted.allSatisfy({ $0.isFinite && abs($0) <= 2 }) else { return nil }
        let offset = Int(window.lowerBound - firstOutput)
        guard offset >= 0, offset + window.count == converted.count else { return nil }
        return Array(converted[offset...])
    }

    /// Encoder for a verified, exact 48 kHz stereo timeline. The producer
    /// owns source coverage; this boundary refuses any incomplete or
    /// non-finite block. The retry worker calls it away from the main actor.
    static func encodeExactPCM(frameCount: Int64, to destination: URL,
                               read: (Range<Int64>) throws -> [Float]) async throws {
        guard frameCount > 0, frameCount <= DeterministicPCMSpan.maximumOutputFrames,
              destination.isFileURL, destination.pathExtension.lowercased() == "m4a",
              !FileManager.default.fileExists(atPath:destination.path)
        else { throw TimingError(detail:"Exact PCM destination or extent is invalid.") }

        var asbd = AudioStreamBasicDescription(mSampleRate:Double(rate),
            mFormatID:kAudioFormatLinearPCM,
            mFormatFlags:kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket:4,mFramesPerPacket:1,mBytesPerFrame:4,
            mChannelsPerFrame:2,mBitsPerChannel:16,mReserved:0)
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator:kCFAllocatorDefault,
            asbd:&asbd,layoutSize:0,layout:nil,magicCookieSize:0,magicCookie:nil,
            extensions:nil,formatDescriptionOut:&desc)
        guard status == noErr, let desc else { throw TimingError(detail:"Exact PCM format could not be created.") }
        let writer = try AVAssetWriter(outputURL:destination,fileType:.m4a)
        let input = AVAssetWriterInput(mediaType:.audio,outputSettings:aac,sourceFormatHint:desc)
        input.expectsMediaDataInRealTime = false
        guard writer.canApply(outputSettings:aac,forMediaType:.audio),writer.canAdd(input)
        else { throw TimingError(detail:"Exact AAC encoder unavailable.") }
        writer.add(input)
        var completed = false
        defer {
            if !completed {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at:destination)
            }
        }
        guard writer.startWriting() else { throw writer.error ?? TimingError(detail:"Exact writer start failed.") }
        writer.startSession(atSourceTime:.zero)
        var cursor: Int64 = 0
        var lastProgress = ProcessInfo.processInfo.systemUptime
        while cursor < frameCount {
            try Task.checkCancellation()
            guard writer.status == .writing,ProcessInfo.processInfo.systemUptime-lastProgress<30
            else { throw writer.error ?? TimingError(detail:"Exact AAC writer stalled.") }
            if !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds:5_000_000)
                continue
            }
            let end = min(frameCount,cursor+4096), count = Int(end-cursor)
            let pcm = try read(cursor..<end)
            guard pcm.count == count*2,pcm.allSatisfy(\.isFinite)
            else { throw TimingError(detail:"Exact PCM producer omitted or invalidated samples.") }
            // Final quantization only: no independent voice clipping.
            let words = pcm.map { sample -> Int16 in
                let scaled = (Double(max(-1,min(1,sample)))*32768).rounded()
                return Int16(max(-32768,min(32767,scaled))).littleEndian
            }
            var block: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(allocator:kCFAllocatorDefault,memoryBlock:nil,
                    blockLength:count*4,blockAllocator:kCFAllocatorDefault,customBlockSource:nil,
                    offsetToData:0,dataLength:count*4,flags:kCMBlockBufferAssureMemoryNowFlag,
                    blockBufferOut:&block) == noErr, let block
            else { throw TimingError(detail:"Exact PCM block allocation failed.") }
            let copy = words.withUnsafeBytes { bytes -> OSStatus in
                guard let address = bytes.baseAddress else { return -1 }
                return CMBlockBufferReplaceDataBytes(with:address,blockBuffer:block,offsetIntoDestination:0,
                    dataLength:count*4)
            }
            guard copy == noErr else { throw TimingError(detail:"Exact PCM block copy failed.") }
            let buffer = try makeBuffer(block:block,format:desc,start:cursor,count:count)
            guard input.append(buffer) else { throw writer.error ?? TimingError(detail:"Exact PCM append failed.") }
            cursor = end; lastProgress = ProcessInfo.processInfo.systemUptime
            await Task.yield()
        }
        input.markAsFinished()
        writer.endSession(atSourceTime:CMTime(value:frameCount,timescale:rate))
        await writer.finishWriting()
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? TimingError(detail:"Exact AAC writer did not finish.") }
        completed = true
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
        let worker = Task.detached(priority: .userInitiated) {
            do { try await encode(job) }
            catch let missing as MissingSourceCoverage {
                try Task.checkCancellation()
                // The failed writer has unwound; do not reuse partial bytes.
                let fm = FileManager.default
                if fm.fileExists(atPath:job.destination.path) { try fm.removeItem(at:job.destination) }
                guard try await NativeExactWAVRetry.render(asset:job.asset,mix:job.mix,pitch:job.pitch,
                    duration:job.duration,to:job.destination) else { throw missing }
#if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--angel-speed-smoke") {
                    let path = fm.temporaryDirectory.appendingPathComponent("Angel-source-clock-retry.txt")
                    try? Data("SOURCE_CLOCK_RETRY_V1: complete source-clock PCM retry after native missing coverage".utf8)
                        .write(to:path,options:.atomic)
                }
#endif
            }
        }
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
