// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import CoreImage
import CoreGraphics
import EditingCore

private enum CaptionStreamIssue: LocalizedError {
    case invalidTimeline, existingDestination, unsupportedVideo, unsupportedAudio
    case cannotRead, cannotWrite, frameGrid(String), invalidBuffer, audioTiming, stalled

    var errorDescription: String? {
        switch self {
        case .invalidTimeline: return "The caption overlay does not match the prepared timeline."
        case .existingDestination: return "A caption export destination already exists."
        case .unsupportedVideo: return "This device cannot encode the requested captioned H.264 canvas."
        case .unsupportedAudio: return "This device cannot decode or encode the source audio mix as stereo AAC."
        case .cannotRead: return "The composed media could not be decoded for caption export."
        case .cannotWrite: return "The captioned video could not be encoded."
        case .frameGrid(let detail): return "The composed video did not provide the exact expected 30 fps frames. " + detail
        case .invalidBuffer: return "Caption export received an unsupported frame buffer."
        case .audioTiming: return "The composed audio did not match the selected timeline's timing."
        case .stalled: return "Caption export stopped making progress. No partial video was published."
        }
    }
}

// These are prebuilt graph snapshots owned by the caller. The exporter
// reads them but never mutates their composition, instructions or mix.
// One detached worker exclusively owns the native reader/writer pipeline.
private struct CaptionStreamInputs: @unchecked Sendable {
    let composition: AVMutableComposition
    let visuals: AVMutableVideoComposition
    let audioMix: AVAudioMix?
    let duration: CMTime
    let overlay: CaptionFrameOverlay
    let destination: URL
}

/// Cancellation can stop an in-progress native read, not only the next
/// loop iteration. Reader state is otherwise exclusively worker-owned.
private final class CaptionReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var reader: AVAssetReader?
    private var cancelled = false

    func register(_ reader: AVAssetReader) {
        lock.lock()
        self.reader = reader
        let stop = cancelled
        lock.unlock()
        if stop, reader.status == .reading { reader.cancelReading() }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let reading = reader
        lock.unlock()
        if let reading {
            // Cancellation handlers may run on the UI actor. Interrupt a
            // blocking native decode from a background queue instead.
            DispatchQueue.global(qos: .utility).async {
                if reading.status == .reading { reading.cancelReading() }
            }
        }
    }
    func clear() {
        lock.lock(); reader = nil; lock.unlock()
    }
}


/// Stream the original composition through its existing video graph once,
/// composite text into decoded frames locally, and encode one H.264/AAC MP4.
/// No intermediate clean encoding, Core Animation export tool, or edits to the
/// shared preview. All decode/CI/encode work is off the UI actor.
@MainActor
enum CaptionBurnExport {
    static func export(composition: AVMutableComposition, visuals: AVMutableVideoComposition,
                       audioMix: AVAudioMix?, duration: CMTime, overlay: CaptionFrameOverlay,
                       to destination: URL) async throws {
        let expected = CMTime(value: overlay.durationTicks, timescale: Project.timescale)
        guard destination.isFileURL, destination.pathExtension.lowercased() == "mp4",
              duration.isNumeric, duration > .zero, CMTimeCompare(duration, expected) == 0,
              visuals.animationTool == nil, visuals.frameDuration.isNumeric,
              CMTimeCompare(visuals.frameDuration, CMTime(value: 1, timescale: 30)) == 0,
              overlay.width > 0, overlay.height > 0, overlay.width <= 4096, overlay.height <= 4096,
              overlay.width.isMultiple(of: 2), overlay.height.isMultiple(of: 2),
              visuals.renderSize == CGSize(width: overlay.width, height: overlay.height),
              CaptionFrameSequence(durationTicks: overlay.durationTicks) != nil else {
            throw CaptionStreamIssue.invalidTimeline
        }
        try Task.checkCancellation()
        let input = CaptionStreamInputs(composition: composition, visuals: visuals, audioMix: audioMix,
                           duration: duration, overlay: overlay, destination: destination)
        let cancellation = CaptionReadCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await run(input, cancellation: cancellation)
        }
        try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: {
            worker.cancel()
            cancellation.cancel()
        })
        // If cancellation wins immediately after the worker completed, the
        // caller must still never see a successful partial/cancelled attempt.
        do { try Task.checkCancellation() }
        catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private nonisolated static func run(_ input: CaptionStreamInputs, cancellation: CaptionReadCancellation) async throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: input.destination.path) else { throw CaptionStreamIssue.existingDestination }
        try Task.checkCancellation()
        let duration = try await input.composition.load(.duration)
        guard duration.isNumeric, CMTimeCompare(duration, input.duration) == 0 else {
            throw CaptionStreamIssue.invalidTimeline
        }
        // A 12fps source actually produced composed PTS 0/1, 3/30,
        // omitting two required ticks despite frameDuration = 1/30. Drive
        // the native compositor from a real, tiny CFR clock on an export-only
        // composition copy. It is never a visible layer or an audio source.
        let clockURL = input.destination.deletingLastPathComponent()
            .appendingPathComponent("zxc-clock-" + UUID().uuidString).appendingPathExtension("mov")
        defer { try? fm.removeItem(at: clockURL) }
        try await makeClock(at: clockURL)
        let clockAsset = AVURLAsset(url: clockURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let sourceClock = try await clockAsset.loadTracks(withMediaType: .video).first,
              let exportComposition = input.composition.mutableCopy() as? AVMutableComposition,
              exportComposition !== input.composition,
              let clock = exportComposition.addMutableTrack(withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid) else { throw CaptionStreamIssue.cannotRead }
        defer { withExtendedLifetime(clockAsset) {} }
        let clockRange = try await sourceClock.load(.timeRange)
        let clockDuration = CMTime(value: 6_000, timescale: Project.timescale)
        guard clockRange.start == .zero, CMTimeCompare(clockRange.duration, clockDuration) == 0 else {
            throw CaptionStreamIssue.frameGrid("Dedicated timing source did not have its exact ten-second duration.")
        }
        var position = CMTime.zero
        while position < input.duration {
            try Task.checkCancellation()
            let remaining = input.duration - position
            let length = min(remaining, clockDuration)
            try clock.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: sourceClock, at: position)
            position = position + length
        }
        let videoTracks = try await exportComposition.loadTracks(withMediaType: .video)
        let audioTracks = try await exportComposition.loadTracks(withMediaType: .audio)
        let originalVideos = try await input.composition.loadTracks(withMediaType: .video)
        let originalAudios = try await input.composition.loadTracks(withMediaType: .audio)
        guard !originalVideos.isEmpty,
              Set(videoTracks.map(\.trackID)) == Set(originalVideos.map(\.trackID) + [clock.trackID]),
              Set(audioTracks.map(\.trackID)) == Set(originalAudios.map(\.trackID)),
              CMTimeCompare(try await exportComposition.load(.duration), input.duration) == 0 else {
            throw CaptionStreamIssue.invalidTimeline
        }
        let reader = try AVAssetReader(asset: exportComposition)
        cancellation.register(reader)
        defer { cancellation.clear() }
        reader.timeRange = CMTimeRange(start: .zero, duration: input.duration)
        let bgra = kCVPixelFormatType_32BGRA
        let videoOutput = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: bgra,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        // The explicit SDR output graph is also a separate mutable copy;
        // never change the player's preview color settings. Make the built-in
        // compositor output Rec.709 before the uniform CI render below.
        guard let exportVisuals = input.visuals.mutableCopy() as? AVMutableVideoComposition,
              exportVisuals !== input.visuals, exportVisuals.animationTool == nil,
              exportVisuals.renderSize == input.visuals.renderSize,
              exportVisuals.instructions.count == input.visuals.instructions.count,
              exportVisuals.customVideoCompositorClass.map({ ObjectIdentifier($0) }) ==
                  input.visuals.customVideoCompositorClass.map({ ObjectIdentifier($0) }),
              CMTimeCompare(exportVisuals.frameDuration, input.visuals.frameDuration) == 0 else {
            throw CaptionStreamIssue.invalidTimeline
        }
        // A clip timeline has a fixed 30fps output schedule, regardless of
        // source frame timing. Set this on the export-only copy explicitly.
        exportVisuals.sourceTrackIDForFrameTiming = clock.trackID
        exportVisuals.frameDuration = CMTime(value: CaptionBurnPlan.frameTicks, timescale: Project.timescale)
        exportVisuals.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        exportVisuals.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        exportVisuals.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        videoOutput.videoComposition = exportVisuals
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw CaptionStreamIssue.cannotRead }
        reader.add(videoOutput)

        let audioOutput: AVAssetReaderAudioMixOutput?
        if audioTracks.isEmpty {
            audioOutput = nil
        } else {
            // Decode/mix all actual audio lanes together at a documented
            // supported PCM→AAC boundary; retain original composition times,
            // including gaps. Stereo output is explicit (not lossless multichannel).
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            output.audioMix = input.audioMix
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CaptionStreamIssue.unsupportedAudio }
            reader.add(output)
            audioOutput = output
        }
        try Task.checkCancellation()
        let writer = try AVAssetWriter(outputURL: input.destination, fileType: .mp4)
        writer.movieTimeScale = Project.timescale
        var published = false
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if !published {
                if writer.status == .writing { writer.cancelWriting() }
                try? fm.removeItem(at: input.destination)
            }
        }
        let w = input.overlay.width, h = input.overlay.height
        let bitrate = min(45_000_000, max(4_000_000, w * h * 7))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw CaptionStreamIssue.unsupportedVideo
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = Project.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: bgra,
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ])
        guard writer.canAdd(videoInput) else { throw CaptionStreamIssue.unsupportedVideo }
        writer.add(videoInput)
        let audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
            ]
            guard writer.canApply(outputSettings: settings, forMediaType: .audio) else {
                throw CaptionStreamIssue.unsupportedAudio
            }
            let track = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            track.expectsMediaDataInRealTime = false
            guard writer.canAdd(track) else { throw CaptionStreamIssue.unsupportedAudio }
            writer.add(track)
            audioInput = track
        } else { audioInput = nil }
        writer.shouldOptimizeForNetworkUse = true
        try Task.checkCancellation()
        guard writer.startWriting() else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw CaptionStreamIssue.invalidBuffer }
        guard reader.startReading() else { throw reader.error ?? CaptionStreamIssue.cannotRead }
        try Task.checkCancellation()
        let ci = CIContext(options: [.cacheIntermediates: false])
        guard let color = CGColorSpace(name: CGColorSpace.itur_709) else { throw CaptionStreamIssue.unsupportedVideo }
        // Bound the output pool. Uniformly color-convert/render even gaps
        // without captions; the same declared SDR input/output path prevents
        // a color flash when transitioning between direct and composited BGRA.
        let renderedLimit = max(2, min(8, (192 * 1024 * 1024) / (w * h * 4)))
        let poolLimit: CFDictionary = [kCVPixelBufferPoolAllocationThresholdKey as String: renderedLimit] as CFDictionary
        guard var cursor = CaptionFrameSequence(durationTicks: input.overlay.durationTicks) else {
            throw CaptionStreamIssue.invalidTimeline
        }
        var pendingVideo: CMSampleBuffer?
        var pendingAudio: CMSampleBuffer?
        var videoFinished = false
        var audioFinished = audioOutput == nil
        var audioCount = 0
        var previousAudioPTS: CMTime?
        var previousAudioEnd: CMTime?
        var lastProgress = ProcessInfo.processInfo.systemUptime
        var appendCount = 0

        // At most one pending decoded buffer per track. Feed whichever
        // native writer input is ready, earliest PTS when both are ready;
        // waiting on video alone can starve the audio input and vice versa.
        while !videoFinished || !audioFinished {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
            guard reader.status == .reading || reader.status == .completed else {
                throw reader.error ?? CaptionStreamIssue.cannotRead
            }
            if pendingVideo == nil, !videoFinished {
                pendingVideo = autoreleasepool { videoOutput.copyNextSampleBuffer() }
                try Task.checkCancellation()
                if pendingVideo == nil {
                    guard reader.status == .reading || reader.status == .completed else {
                        throw reader.error ?? CaptionStreamIssue.cannotRead
                    }
                    videoFinished = true
                    videoInput.markAsFinished()
                }
            }
            if pendingAudio == nil, !audioFinished, let audioOutput {
                pendingAudio = autoreleasepool { audioOutput.copyNextSampleBuffer() }
                try Task.checkCancellation()
                if pendingAudio == nil {
                    guard reader.status == .reading || reader.status == .completed else {
                        throw reader.error ?? CaptionStreamIssue.cannotRead
                    }
                    audioFinished = true
                    audioInput?.markAsFinished()
                }
            }
            if videoFinished && audioFinished { break }
            let videoReady = pendingVideo != nil && videoInput.isReadyForMoreMediaData
            let audioReady = pendingAudio != nil && audioInput?.isReadyForMoreMediaData == true
            let preferAudio: Bool
            if videoReady, audioReady, let v = pendingVideo, let a = pendingAudio {
                preferAudio = CMTimeCompare(CMSampleBufferGetOutputPresentationTimeStamp(a),
                                            CMSampleBufferGetOutputPresentationTimeStamp(v)) <= 0
            } else { preferAudio = audioReady && !videoReady }

            var progress = false
            if videoReady, !preferAudio, let video = pendingVideo {
                let raw = CMSampleBufferGetPresentationTimeStamp(video)
                let output = CMSampleBufferGetOutputPresentationTimeStamp(video)
                var next = cursor
                guard output.isNumeric, output.epoch == 0,
                      let tick = next.acceptNative(value: output.value, timescale: output.timescale) else {
                    let expected = cursor.acceptedCount * CaptionBurnPlan.frameTicks
                    throw CaptionStreamIssue.frameGrid("Frame \(cursor.acceptedCount)/\(cursor.frameCount): expected \(expected)/600, raw \(raw.value)/\(raw.timescale), output \(output.value)/\(output.timescale), epoch \(output.epoch).")
                }
                // Write the exact project tick, never a rounded native
                // representation. Cursor still rejects gaps and duplicates.
                let time = CMTime(value: tick, timescale: Project.timescale)
                let appended: Bool
                do {
                    appended = try autoreleasepool {
                        try appendVideo(video, time: time, tick: tick, overlay: input.overlay,
                                        adaptor: adaptor, pool: pool, poolLimit: poolLimit, context: ci, color: color)
                    }
                } catch {
                    throw writer.error ?? error
                }
                if appended {
                    cursor = next
                    pendingVideo = nil
                    progress = true
                }
            }
            if !progress, audioReady, let sample = pendingAudio, let track = audioInput {
                let timing = try validateAudio(sample, duration: input.duration,
                                               previousPTS: previousAudioPTS, previousEnd: previousAudioEnd)
                guard track.append(sample) else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
                previousAudioPTS = timing.pts
                previousAudioEnd = timing.end
                audioCount += 1
                pendingAudio = nil
                progress = true
            }
            if progress {
                lastProgress = ProcessInfo.processInfo.systemUptime
                appendCount += 1
                if appendCount.isMultiple(of: 4) { await Task.yield() }
            } else {
                guard ProcessInfo.processInfo.systemUptime - lastProgress < 30 else { throw CaptionStreamIssue.stalled }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try Task.checkCancellation()
        guard cursor.isComplete else { throw CaptionStreamIssue.frameGrid("Reader ended after \(cursor.acceptedCount) of \(cursor.frameCount) expected frames.") }
        guard audioOutput == nil || audioCount > 0 else { throw CaptionStreamIssue.audioTiming }
        let readerDeadline = ProcessInfo.processInfo.systemUptime + 30
        while reader.status == .reading {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < readerDeadline else { throw CaptionStreamIssue.stalled }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard reader.status == .completed else { throw reader.error ?? CaptionStreamIssue.cannotRead }
        // The last frame may start less than 1/30s before this exact endpoint;
        // the cursor required its real timestamp, and the session end trims
        // the nominal final frame/PCM packet to the actual timeline duration.
        writer.endSession(atSourceTime: input.duration)
        writer.finishWriting { }
        let finishDeadline = ProcessInfo.processInfo.systemUptime + 120
        while writer.status == .writing {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < finishDeadline else { throw CaptionStreamIssue.stalled }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
        published = true
    }

    /// Encode only a 16x16 constant timing signal, not the user's pixels.
    /// A ten-second source caps composition edits at 360 for a one-hour plan.
    /// Exact 600Hz timestamps and disabled frame reordering are deliberate.
    private nonisolated static func makeClock(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieTimeScale = Project.timescale
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 16, AVVideoHeightKey: 16,
            AVVideoCompressionPropertiesKey: [AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoAllowFrameReorderingKey: false, AVVideoMaxKeyFrameIntervalKey: 30]
        ])
        input.expectsMediaDataInRealTime = false
        input.mediaTimeScale = Project.timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 16, kCVPixelBufferHeightKey as String: 16,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]])
        guard writer.canAdd(input) else { throw CaptionStreamIssue.unsupportedVideo }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
        var complete = false
        defer { if !complete && writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw CaptionStreamIssue.invalidBuffer }
        var slot: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &slot) == kCVReturnSuccess, let buffer = slot,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw CaptionStreamIssue.invalidBuffer }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw CaptionStreamIssue.invalidBuffer }
            let row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<16 {
                let pixels = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<16 { pixels[x * 4] = 0; pixels[x * 4 + 1] = 0; pixels[x * 4 + 2] = 0; pixels[x * 4 + 3] = 255 }
            }
        }
        for frame in Int64(0)..<300 {
            let deadline = ProcessInfo.processInfo.systemUptime + 30
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw writer.error ?? CaptionStreamIssue.stalled
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try Task.checkCancellation()
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: frame * CaptionBurnPlan.frameTicks,
                                                                          timescale: Project.timescale)) else {
                throw writer.error ?? CaptionStreamIssue.cannotWrite
            }
        }
        writer.endSession(atSourceTime: CMTime(value: 6_000, timescale: Project.timescale))
        input.markAsFinished()
        writer.finishWriting { }
        let deadline = ProcessInfo.processInfo.systemUptime + 30
        while writer.status == .writing {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw CaptionStreamIssue.stalled }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try Task.checkCancellation()
        guard writer.status == .completed else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
        complete = true
    }

    /// Returns false only for temporary pool backpressure. Do not advance the
    /// timestamp cursor or remove the pending sample until writer append succeeds.
    private nonisolated static func appendVideo(_ sample: CMSampleBuffer, time: CMTime, tick: Int64,
                                               overlay: CaptionFrameOverlay, adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                               pool: CVPixelBufferPool, poolLimit: CFDictionary,
                                               context: CIContext, color: CGColorSpace) throws -> Bool {
        try Task.checkCancellation()
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
              let source = CMSampleBufferGetImageBuffer(sample),
              CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(source) == overlay.width,
              CVPixelBufferGetHeight(source) == overlay.height else { throw CaptionStreamIssue.invalidBuffer }
        var rendered: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, poolLimit, &rendered)
        if status == kCVReturnWouldExceedAllocationThreshold { return false }
        guard status == kCVReturnSuccess, let buffer = rendered else { throw CaptionStreamIssue.invalidBuffer }
        let frame = CIImage(cvPixelBuffer: source, options: [.colorSpace: color])
        // For no-caption frames the immutable overlay returns the source
        // unchanged. Render it through the same color pipeline regardless.
        let image = try overlay.composite(frame, atTick: tick)
        let bounds = CGRect(x: 0, y: 0, width: overlay.width, height: overlay.height)
        guard image.extent == bounds else { throw CaptionStreamIssue.invalidBuffer }
        context.render(image, to: buffer, bounds: bounds, colorSpace: color)
        // Tag only the writer-owned output buffer, never a reader's frame.
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, color, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try Task.checkCancellation()
        guard adaptor.append(buffer, withPresentationTime: time) else { throw CaptionStreamIssue.cannotWrite }
        return true
    }

    private nonisolated static func validateAudio(_ sample: CMSampleBuffer, duration: CMTime,
                                                 previousPTS: CMTime?, previousEnd: CMTime?) throws -> (pts: CMTime, end: CMTime) {
        guard CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) > 0,
              let format = CMSampleBufferGetFormatDescription(sample),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
            throw CaptionStreamIssue.unsupportedAudio
        }
        let pcm = description.pointee
        guard pcm.mFormatID == kAudioFormatLinearPCM, pcm.mSampleRate == 48_000,
              pcm.mChannelsPerFrame == 2, pcm.mBitsPerChannel == 16, pcm.mBytesPerFrame == 4,
              pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0 else {
            throw CaptionStreamIssue.unsupportedAudio
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let length = CMSampleBufferGetOutputDuration(sample)
        let end = start + length
        let oneSample = CMTime(value: 1, timescale: 48_000)
        // Preserve the reader's PCM buffer and native PTS (including attached
        // trim information). Accept at most one sample of rational rounding
        // at the final boundary; writer.endSession performs the actual trim.
        guard pts.isNumeric, start.isNumeric, length.isNumeric, length > .zero, end.isNumeric,
              start >= .zero, start < duration, end > start, end <= duration + oneSample,
              previousPTS.map({ pts > $0 }) ?? true,
              previousEnd.map({ start + oneSample >= $0 }) ?? true else { throw CaptionStreamIssue.audioTiming }
        return (pts, end)
    }
}
