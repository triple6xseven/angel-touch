// SPDX-License-Identifier: MIT
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import EditingCore
import Foundation

/// Checks the pinned MP4 before the queue publishes it. The prepared composition
/// already contains trim, retiming, lane placement and gaps. Rebuilding those
/// from project clips would lose short/delayed embedded audio.
enum ExportTrackCoverageCheck {
    enum Stream: String { case audio, video }

    struct Gap: LocalizedError {
        let kind: Stream
        let interval: Range<Int64>
        let stage: String

        var errorDescription: String? {
            let scale = Double(ExportTrackCoverage.timescale)
            let key = kind == .audio
                ? "Audio is incomplete from %.3f to %.3f s. Retry this export."
                : "Video is incomplete from %.3f to %.3f s. Retry this export."
            let message = ExportStudioText.format(key, Double(interval.lowerBound) / scale, Double(interval.upperBound) / scale)
#if DEBUG
            return message + " [" + stage + "]"
#else
            return message
#endif
        }
    }

    private struct Failure: LocalizedError {
        let reason: String
        init(_ reason: String) { self.reason = reason }
        var errorDescription: String? { ExportStudioText.string(reason) }
    }

    static func verify(original: AVAsset, output: URL, expectedTicks: Int64, forceDecodedVideo: Bool = false,
                       forceDecodedAudio: Bool = false) async throws {
        try Task.checkCancellation()
        guard output.isFileURL else { throw Failure("Expected a local movie.") }
        let movie = AVURLAsset(url: output, options: [
            AVURLAssetPreferPreciseDurationAndTimingKey: true,
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        let pictures = try await movie.loadTracks(withMediaType: .video)
        guard pictures.count == 1, let video = pictures.first else {
            throw Failure("The export needs one video track.")
        }
        let sounds = try await movie.loadTracks(withMediaType: .audio)
        var audioRequired = try ExportTrackCoverage(expectedTicks: expectedTicks)
        let sources = try await original.loadTracks(withMediaType: .audio)
        for source in sources {
            try await recordEdits(source, into: &audioRequired)
        }
        // A zero-gain mix or a silent recording still has real audio packets.
        // Never gate coverage on amplitude or on the number of input lanes.
        if !audioRequired.isEmpty {
            guard sounds.count == 1, let audio = sounds.first,
                  let format = try await audio.load(.formatDescriptions).first,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else {
                throw Failure("The export is missing its mixed audio track or its audio format.")
            }
            let tolerance = try ExportTrackCoverage.packetTolerance(
                sampleRate: asbd.mSampleRate, framesPerPacket: asbd.mFramesPerPacket)
            try await verifyTrack(audio, in: movie, kind: .audio, required: audioRequired,
                                  expectedTicks: expectedTicks, tolerance: tolerance, forceDecodedAudio:forceDecodedAudio)
        } else if !sounds.isEmpty {
            throw Failure("The export contains unexpected audio.")
        }

        // MediaPipeline supplies black frames even in gaps and audio-only edits.
        var videoRequired = try ExportTrackCoverage(expectedTicks: expectedTicks)
        try videoRequired.record(start: 0, end: videoRequired.end)
        try await verifyTrack(video, in: movie, kind: .video, required: videoRequired,
                              expectedTicks: expectedTicks, tolerance: ExportTrackCoverage.frameTolerance,
                              forceDecodedVideo: forceDecodedVideo)
        try Task.checkCancellation()
    }

    private static func recordEdits(_ track: AVAssetTrack, into proof: inout ExportTrackCoverage) async throws {
        let segments = try await track.load(.segments)
        if segments.isEmpty {
            // Some readers expose only the track range. Output still has to
            // pass an independent compressed-sample check.
            try record(try await track.load(.timeRange), into: &proof, context: "source track range")
        } else {
            for segment in segments where !segment.isEmpty {
                try Task.checkCancellation()
                try record(segment.timeMapping.target, into: &proof, context: "track edit mapping")
            }
        }
    }

    private static func verifyTrack(_ track: AVAssetTrack, in movie: AVAsset, kind: Stream,
                                    required: ExportTrackCoverage, expectedTicks: Int64,
                                    tolerance: Int64, forceDecodedVideo: Bool = false,
                                    forceDecodedAudio: Bool = false) async throws {
        func check(_ actual: ExportTrackCoverage, stage: String) throws {
            if let gap = try actual.firstMissing(in: required, tolerance: tolerance) {
                throw Gap(kind: kind, interval: gap, stage: stage)
            }
        }

        var range = try ExportTrackCoverage(expectedTicks: expectedTicks)
        try record(try await track.load(.timeRange), into: &range, context: kind.rawValue + " output range")
        try check(range, stage: "range")
        var edits = try ExportTrackCoverage(expectedTicks: expectedTicks)
        try await recordEdits(track, into: &edits)
        try check(edits, stage: "edits")

        // No decoder, pixel buffer or waveform. Read one track at a time,
        // retaining only the union of presentation intervals, never the movie.
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: movie)
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw Failure("Cannot inspect the exported media packets.") }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot start reading the exported tracks.") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var packets = try ExportTrackCoverage(expectedTicks: expectedTicks)
        var admission = ExportTrackCoverage.PacketAdmission()
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = stream.copyNextSampleBuffer() else { return false }
                try recordPackets(sample,kind:kind,admission:&admission,into:&packets)
                return true
            }
            if !consumed { break }
        }
        // EOF can be delivered before the reader publishes its terminal state.
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure("Exported track read failed.") }
        try check(packets, stage: "compressed")
        if kind == .video && (admission.requiresDecodedProof || forceDecodedVideo) {
            // An empty/untimed control event is not evidence of media.
            // Retain every compressed interval requirement AND enumerate
            // actual decoded pixel buffers independently when ambiguous.
            let decoded = try await decodedVideoCoverage(track, in: movie, expectedTicks: expectedTicks,
                                                         exerciseMissingDuration: forceDecodedVideo)
            try check(decoded, stage: "decoded")
        } else if kind == .audio && (admission.requiresDecodedProof || forceDecodedAudio) {
            // Audio controls are not samples. Independent actual PCM coverage
            // must corroborate the original compressed proof and edit span.
            let decoded = try await decodedAudioCoverage(track,in:movie,expectedTicks:expectedTicks)
            try check(decoded, stage: "decoded")
        }
    }

    private static func decodedAudioCoverage(_ track: AVAssetTrack, in movie: AVAsset,
                                             expectedTicks: Int64) async throws -> ExportTrackCoverage {
        let reader = try AVAssetReader(asset:movie)
        let stream = AVAssetReaderTrackOutput(track:track,outputSettings:[
            AVFormatIDKey:kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey:16,AVLinearPCMIsFloatKey:false,
            AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false
        ])
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw Failure("Cannot decode export audio for coverage.") }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot start decoded audio verification.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var proof = try ExportTrackCoverage(expectedTicks:expectedTicks)
        var controls = ExportTrackCoverage.PacketAdmission()
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = stream.copyNextSampleBuffer() else { return false }
                let count = CMSampleBufferGetNumSamples(sample)
                let bytes = CMSampleBufferGetTotalSampleSize(sample)
                let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                let duration = CMSampleBufferGetOutputDuration(sample)
                switch controls.classify(samples:count,bytes:bytes,ready:CMSampleBufferDataIsReady(sample),
                    clock:eventClock(pts,proof:proof),zeroDuration:duration.isNumeric && duration == .zero,
                    video:false,payload:hasPayload(sample,bytes:bytes),droppedFrame:hasDroppedFrame(sample)) {
                case .audioControlCandidate: return true
                case .invalid,.videoControlCandidate:
                    throw Failure("Invalid decoded audio packet: " + timeDetails(pts,duration))
                case .media: break
                }
                guard let format = CMSampleBufferGetFormatDescription(sample),
                      let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                      let block = CMSampleBufferGetDataBuffer(sample),
                      pcm.mFormatID == kAudioFormatLinearPCM,pcm.mBitsPerChannel == 16,
                      pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
                      pcm.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0,
                      pcm.mSampleRate.isFinite,(8_000...192_000).contains(pcm.mSampleRate),
                      pcm.mSampleRate.rounded(.towardZero) == pcm.mSampleRate else {
                    throw Failure("Decoded audio is not supported interleaved PCM.")
                }
                let frames = try ExportTrackCoverage.pcmFrameCount(frames:count,channels:Int(pcm.mChannelsPerFrame),
                    bytesPerFrame:Int(pcm.mBytesPerFrame),sampleBytes:bytes,blockBytes:CMBlockBufferGetDataLength(block))
                let raw = CMSampleBufferGetPresentationTimeStamp(sample)
                let rawLength = CMTime(value:frames,timescale:Int32(pcm.mSampleRate))
                // Output trims may remove priming or tail samples, never
                // extend the proven physical PCM frame interval.
                guard raw.isNumeric,raw.epoch == 0,pts.isNumeric,pts.epoch == 0,
                      duration.isNumeric,duration >= .zero,
                      pts >= raw,CMTimeAdd(pts,duration) <= CMTimeAdd(raw,rawLength) else {
                    throw Failure("Decoded audio exceeded physical PCM frames: " + timeDetails(pts,duration)
                                  + " raw=" + timeDetails(raw,rawLength))
                }
                if duration > .zero {
                    try record(CMTimeRange(start:pts,duration:duration),into:&proof,context:"decoded PCM")
                }
                return true
            }
            if !consumed { break }
        }
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds:5_000_000)
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure("Decoded audio verification failed.") }
        return proof
    }

    private static func eventClock(_ pts: CMTime, proof: ExportTrackCoverage) -> ExportTrackCoverage.PacketAdmission.Clock {
        ExportTrackCoverage.PacketAdmission.clock(
            value: pts.value, scale: pts.timescale, epoch: pts.epoch,
            valid: pts.isValid, numeric: pts.isNumeric,
            expectedTicks: proof.end / Int64(ExportTrackCoverage.timescale / Project.timescale))
    }

    private static func hasPayload(_ sample: CMSampleBuffer, bytes: Int) -> Bool {
        bytes > 0 || CMSampleBufferGetImageBuffer(sample) != nil ||
            CMSampleBufferGetDataBuffer(sample).map { CMBlockBufferGetDataLength($0) > 0 } == true
    }

    private static func hasDroppedFrame(_ sample: CMSampleBuffer) -> Bool {
        CMGetAttachment(sample, key:kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut:nil) != nil
    }

    /// Only ambiguous video exports need this extra compressed pass. Build
    /// individual exact packet intervals, then require a real decoded picture
    /// at each claimed timestamp. An empty control never creates a key.
    private static func videoPacketWitness(_ track: AVAssetTrack, in movie: AVAsset,
                                           expectedTicks: Int64) async throws -> ExportTrackCoverage.DecodedFrameWitness {
        let reader = try AVAssetReader(asset: movie)
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw Failure("Cannot inspect video frame timestamps.") }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot read video frame timestamps.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let bounds = try ExportTrackCoverage(expectedTicks: expectedTicks)
        var controls = ExportTrackCoverage.PacketAdmission()
        var witness = ExportTrackCoverage.DecodedFrameWitness()
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = stream.copyNextSampleBuffer() else { return false }
                let count = CMSampleBufferGetNumSamples(sample)
                let bytes = CMSampleBufferGetTotalSampleSize(sample)
                let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                let duration = CMSampleBufferGetOutputDuration(sample)
                switch controls.classify(samples:count, bytes:bytes, ready:CMSampleBufferDataIsReady(sample),
                    clock:eventClock(pts,proof:bounds),zeroDuration:duration.isNumeric && duration == .zero,
                    video:true,payload:hasPayload(sample,bytes:bytes),droppedFrame:hasDroppedFrame(sample)) {
                case .videoControlCandidate: return true
                case .invalid,.audioControlCandidate: throw Failure("Invalid compressed frame witness: " + timeDetails(pts,duration))
                case .media: break
                }
                // An aggregate duration cannot establish individual frame
                // boundaries. Fail closed if compressed video is grouped.
                guard count == 1, duration.isNumeric, duration > .zero else {
                    throw Failure("Missing individual compressed frame timing: " + timeDetails(pts,duration))
                }
                let start = try exactTick(pts)
                let end = try exactTick(CMTimeAdd(pts,duration))
                do { try witness.register(start:start,end:end) }
                catch { throw Failure("Invalid or duplicate compressed frame timing: " + timeDetails(pts,duration)) }
                return true
            }
            if !consumed { break }
        }
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds:5_000_000)
        }
        guard reader.status == .completed else { throw reader.error ?? Failure("Video frame timestamp read failed.") }
        return witness
    }

    private static func timeDetails(_ pts: CMTime, _ duration: CMTime) -> String {
        "pts=\(pts.value)/\(pts.timescale) valid=\(pts.isValid) epoch=\(pts.epoch) duration=\(duration.value)/\(duration.timescale) valid=\(duration.isValid)"
    }

    private static func exactTick(_ time: CMTime) throws -> Int64 {
        let tick = CMTimeConvertScale(time,timescale:ExportTrackCoverage.timescale,method:.roundHalfAwayFromZero)
        guard time.isNumeric, time.epoch == 0, tick.isNumeric, tick == time else {
            throw Failure("Unrepresentable exact video timestamp: " + timeDetails(time,.invalid))
        }
        return tick.value
    }

    private static func recordDecodedPicture(_ sample: CMSampleBuffer, duration: CMTime,
                                              witness: inout ExportTrackCoverage.DecodedFrameWitness,
                                              proof: inout ExportTrackCoverage) throws {
        let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
              let pixel = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetWidth(pixel) > 0, CVPixelBufferGetHeight(pixel) > 0,
              !hasDroppedFrame(sample) else { throw Failure("Invalid decoded picture witness.") }
        let start = try exactTick(pts)
        let decodedEnd: Int64?
        if duration.isNumeric && duration > .zero {
            decodedEnd = try exactTick(CMTimeAdd(pts,duration))
        } else if !duration.isValid || (duration.isNumeric && duration == .zero) {
            decodedEnd = nil
        } else {
            throw Failure("Invalid decoded picture duration: " + timeDetails(pts,duration))
        }
        let range = try witness.claim(start:start,decodedEnd:decodedEnd)
        try proof.record(start:range.lowerBound,end:range.upperBound)
    }

    private static func decodedVideoCoverage(_ track: AVAssetTrack, in movie: AVAsset,
                                             expectedTicks: Int64, exerciseMissingDuration: Bool) async throws -> ExportTrackCoverage {
        var witness = try await videoPacketWitness(track,in:movie,expectedTicks:expectedTicks)
        let reader = try AVAssetReader(asset: movie)
        let stream = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        stream.alwaysCopiesSampleData = false
        guard reader.canAdd(stream) else { throw Failure("Cannot decode exported video for coverage.") }
        reader.add(stream)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot start decoded video verification.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var proof = try ExportTrackCoverage(expectedTicks: expectedTicks)
        var controls = ExportTrackCoverage.PacketAdmission()
        var exercised = false
        while true {
            try Task.checkCancellation()
            let consumed = try autoreleasepool { () throws -> Bool in
                guard let sample = stream.copyNextSampleBuffer() else { return false }
                let count = CMSampleBufferGetNumSamples(sample)
                let pts = CMSampleBufferGetOutputPresentationTimeStamp(sample)
                let duration = CMSampleBufferGetOutputDuration(sample)
                if CMSampleBufferDataIsReady(sample), count == 1,
                   let pixel = CMSampleBufferGetImageBuffer(sample),
                   CVPixelBufferGetWidth(pixel) > 0, CVPixelBufferGetHeight(pixel) > 0,
                   !hasDroppedFrame(sample) {
                    if exerciseMissingDuration && !exercised, pts.isNumeric, pts >= .zero,
                       let start = try? exactTick(pts), start < proof.end {
                        // Omit only duration metadata on a real decoded pixel;
                        // use a disposable copy of the exact compressed map.
                        var control = witness
                        var controlProof = try ExportTrackCoverage(expectedTicks:expectedTicks)
                        try recordDecodedPicture(sample,duration:.invalid,witness:&control,proof:&controlProof)
                        guard !controlProof.isEmpty else { throw Failure("Missing-duration witness did not cover a picture.") }
                        let before = controlProof
                        do {
                            try recordDecodedPicture(sample,duration:.zero,witness:&control,proof:&controlProof)
                            throw Failure("A duplicate decoded picture was accepted.")
                        } catch ExportTrackCoverage.Issue.invalidTime { }
                        guard try before.firstMissing(in:controlProof,tolerance:0) == nil,
                              try controlProof.firstMissing(in:before,tolerance:0) == nil else {
                            throw Failure("Duplicate decoded picture changed coverage.")
                        }
                        exercised = true
                    }
                    do { try recordDecodedPicture(sample,duration:duration,witness:&witness,proof:&proof) }
                    catch { throw Failure("Decoded picture witness failed: " + timeDetails(pts,duration) + " " + error.localizedDescription) }
                } else {
                    let bytes = CMSampleBufferGetTotalSampleSize(sample)
                    guard controls.classify(samples:count,bytes:bytes,ready:CMSampleBufferDataIsReady(sample),
                        clock:eventClock(pts, proof: proof),zeroDuration:duration.isNumeric && duration == .zero, video:true,
                        payload:hasPayload(sample,bytes:bytes),
                        droppedFrame:hasDroppedFrame(sample)) == .videoControlCandidate else {
                        throw Failure("The decoded export contains an unreadable video frame.")
                    }
                }
                return true
            }
            if !consumed { break }
        }
        for _ in 0..<200 {
            if reader.status != .reading { break }
            try await Task.sleep(nanoseconds:5_000_000)
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw reader.error ?? Failure("Decoded video verification failed.") }
        guard !exerciseMissingDuration || exercised else { throw Failure("Missing-duration picture fixture did not run.") }
        return proof
    }

    private static func recordPackets(_ sample: CMSampleBuffer,kind:Stream,admission: inout ExportTrackCoverage.PacketAdmission,into proof: inout ExportTrackCoverage) throws {
        let count=CMSampleBufferGetNumSamples(sample)
        let ready=CMSampleBufferDataIsReady(sample)
        let bytes=CMSampleBufferGetTotalSampleSize(sample)
        let pts=CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let duration=CMSampleBufferGetOutputDuration(sample)
        switch admission.classify(samples: count, bytes: bytes, ready: ready,
                                  clock: eventClock(pts, proof: proof),
                                  zeroDuration: duration.isNumeric && duration == .zero,
                                  video: kind == .video,
                                  payload: hasPayload(sample,bytes:bytes),
                                  droppedFrame: hasDroppedFrame(sample)) {
        case .videoControlCandidate,.audioControlCandidate:
            // No interval; compressed coverage and decoded corroboration
            // are both mandatory even when the reader emits only events.
            return
        case .media: break
        case .invalid:
            let marker="track=\(kind.rawValue) samples=\(count) ready=\(ready) bytes=\(bytes) pts=\(pts.value)/\(pts.timescale) duration=\(duration.value)/\(duration.timescale)"
            throw Failure("The export contains an empty or unreadable packet. "+marker)
        }
        if count > 1 {
            var entries = 0
            guard CMSampleBufferGetOutputSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil,
                                                              entriesNeededOut: &entries) == noErr,
                  entries == 1 || (entries == count && entries <= 65_536) else {
                throw Failure("Cannot inspect grouped packet timing.")
            }
            if entries > 1 {
                // Buffer duration is a sum. For nonuniform or reordered packets
                // it cannot identify gaps between individual presentations.
                let empty = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid,
                                               decodeTimeStamp: .invalid)
                var timings = Array(repeating: empty, count: entries)
                let status = timings.withUnsafeMutableBufferPointer { buffer in
                    CMSampleBufferGetOutputSampleTimingInfoArray(sample, entryCount: entries,
                        arrayToFill: buffer.baseAddress, entriesNeededOut: nil)
                }
                guard status == noErr else { throw Failure("Cannot read grouped packet timing.") }
                for timing in timings where timing.duration != .zero {
                    try record(CMTimeRange(start: timing.presentationTimeStamp, duration: timing.duration), into: &proof, context: kind.rawValue + " grouped packet")
                }
                return
            }
        }
        // A single timing entry describes contiguous samples. Use the complete
        // buffer's output timing so AAC priming and trailing trim are excluded.
        if duration == .zero { return }
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        try record(CMTimeRange(start: start, duration: duration), into: &proof, context: kind.rawValue + " packet")
    }

    private static func record(_ range: CMTimeRange, into proof: inout ExportTrackCoverage, context: String) throws {
        guard range.isValid, range.duration.isNumeric, range.duration > .zero,
              range.start.isNumeric, range.start.epoch == 0 else {
            throw Failure("Invalid media interval in export coverage. " + context + " " + timeDetails(range.start,range.duration))
        }
        let start = CMTimeConvertScale(range.start, timescale: ExportTrackCoverage.timescale,
                                       method: .roundHalfAwayFromZero)
        let end = CMTimeConvertScale(CMTimeRangeGetEnd(range), timescale: ExportTrackCoverage.timescale,
                                     method: .roundHalfAwayFromZero)
        guard start.isNumeric, end.isNumeric, start < end else {
            throw Failure("Invalid media timestamps in export coverage. " + context + " " + timeDetails(range.start,range.duration))
        }
        try proof.record(start: start.value, end: end.value)
    }
}
