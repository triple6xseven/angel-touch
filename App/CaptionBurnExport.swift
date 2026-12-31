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
    case cannotRead, cannotWrite, frameGrid(String), invalidBuffer, audioTiming(String), stalled

    var errorDescription: String? {
        switch self {
        case .invalidTimeline: return "The caption overlay does not match the prepared timeline."
        case .existingDestination: return "A caption export destination already exists."
        case .unsupportedVideo: return "This device cannot encode the requested captioned video canvas."
        case .unsupportedAudio: return "This device cannot decode or encode the source audio mix as stereo AAC."
        case .cannotRead: return "The composed media could not be decoded for caption export."
        case .cannotWrite: return "The captioned video could not be encoded."
        case .frameGrid(let detail): return "The composed video did not provide the exact expected 30 fps frames. " + detail
        case .invalidBuffer: return "Caption export received an unsupported frame buffer."
        case .audioTiming(let detail): return "The composed audio did not match the selected timeline's timing. " + detail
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
    let blackOnly: Bool
    let boundedQueuedSuffixRecovery: Bool
    let debugPicturePrefix: URL?
    let destination: URL
}

/// Cancellation can stop an in-progress native read, not only the next
/// loop iteration. Reader state is otherwise exclusively worker-owned.
private final class CaptionReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var readers: [AVAssetReader] = []
    private var cancelled = false

    func register(_ reader: AVAssetReader) {
        lock.lock()
        readers.append(reader)
        let stop = cancelled
        lock.unlock()
        if stop, reader.status == .reading { reader.cancelReading() }
    }
    func cancel() {
        lock.lock()
        cancelled = true
        let reading = readers
        lock.unlock()
        if !reading.isEmpty {
            // Cancellation handlers may run on the UI actor. Interrupt a
            // blocking native decode from a background queue instead.
            DispatchQueue.global(qos: .utility).async {
                for reader in reading where reader.status == .reading { reader.cancelReading() }
            }
        }
    }
    func clear() {
        lock.lock(); readers.removeAll(); lock.unlock()
    }
}


/// Render the existing picture graph to a temporary high-quality silent
/// movie, then stream its decoded frames through the caption overlay and write
/// H.264 or HEVC/AAC. The native composition reader skipped required CFR ticks even
/// with a dedicated clock, so use the standard clean-export engine first.
/// No Core Animation tool or edits to shared preview; audio is encoded once.
@MainActor
enum CaptionBurnExport {
    @discardableResult
    static func export(composition: AVMutableComposition, visuals: AVMutableVideoComposition,
                       audioMix: AVAudioMix?, duration: CMTime, overlay: CaptionFrameOverlay,
                       blackOnly: Bool, to destination: URL, boundedQueuedSuffixRecovery: Bool = false,
                       debugPicturePrefix: URL? = nil) async throws -> Bool {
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
        if boundedQueuedSuffixRecovery {
            guard let resolution = CanvasResolution(width: overlay.width, height: overlay.height),
                  CaptionFrameSequence.permitsQueuedSuffixRecovery(durationTicks: overlay.durationTicks,
                      withinUHD: !resolution.exceedsUHD, queued: true) else { throw CaptionStreamIssue.invalidTimeline }
        }
#if DEBUG
        guard debugPicturePrefix == nil || boundedQueuedSuffixRecovery else { throw CaptionStreamIssue.invalidTimeline }
#else
        guard debugPicturePrefix == nil else { throw CaptionStreamIssue.invalidTimeline }
#endif
        try Task.checkCancellation()
        let input = CaptionStreamInputs(composition: composition, visuals: visuals, audioMix: audioMix,
                           duration: duration, overlay: overlay, blackOnly: blackOnly, boundedQueuedSuffixRecovery: boundedQueuedSuffixRecovery,
                           debugPicturePrefix: debugPicturePrefix, destination: destination)
        let cancellation = CaptionReadCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await run(input, cancellation: cancellation)
        }
        let extendedSuffix = try await withTaskCancellationHandler(operation: {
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
        return extendedSuffix
    }

    private nonisolated static func run(_ input: CaptionStreamInputs, cancellation: CaptionReadCancellation) async throws -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: input.destination.path) else { throw CaptionStreamIssue.existingDestination }
        try Task.checkCancellation()
        let duration = try await input.composition.load(.duration)
        guard duration.isNumeric, CMTimeCompare(duration, input.duration) == 0 else {
            throw CaptionStreamIssue.invalidTimeline
        }
        // The native composition reader actually returned 0/1 then 3/30
        // on the 12fps fixture, even with a dedicated 30fps clock track.
        // Use the ordinary AVAssetExportSession picture graph instead. A
        // video-only intermediate costs an extra video encode and disk I/O,
        // but avoids re-encoding the original audio mix or altering preview.
        let intermediateURL = input.destination.deletingLastPathComponent()
            .appendingPathComponent("zxc-caption-picture-" + UUID().uuidString).appendingPathExtension("mp4")
        defer { try? fm.removeItem(at: intermediateURL) }
        let audioTracks = try await input.composition.loadTracks(withMediaType: .audio)
        let highResolution = max(input.overlay.width, input.overlay.height) > 1920
        // Preserve the actual graded compositor's explicit sRGB transfer;
        // neutral and black-only projects retain the qualified 709 path.
        let gradedSRGB = input.visuals.customVideoCompositorClass.map { ObjectIdentifier($0) } ==
            ObjectIdentifier(GradeVideoCompositor.self)
        let transfer = gradedSRGB ? AVVideoTransferFunction_IEC_sRGB : AVVideoTransferFunction_ITU_R_709_2
        let bufferTransfer = gradedSRGB ? kCVImageBufferTransferFunction_sRGB : kCVImageBufferTransferFunction_ITU_R_709_2
        let bgra = kCVPixelFormatType_32BGRA
        var reader: AVAssetReader?
        var videoOutput: AVAssetReaderTrackOutput?
        var retainedPicture: AVURLAsset?
        var nominalFPS: Float = 30
        defer { cancellation.clear(); withExtendedLifetime(retainedPicture) {} }
        // A purely audio project has no picture sources. Its declared black
        // plate is a synthetic background, not missing visual media. Native
        // source export produced only 101/150 frames on the 5s fixture. Build
        // the intentional opaque black canvas directly on every output tick;
        // never use this path for a project containing an actual picture.
        if !input.blackOnly {
            guard let pictureComposition = input.composition.mutableCopy() as? AVMutableComposition,
                  pictureComposition !== input.composition,
                  let exportVisuals = input.visuals.mutableCopy() as? AVMutableVideoComposition,
                  exportVisuals !== input.visuals, exportVisuals.animationTool == nil,
                  exportVisuals.renderSize == input.visuals.renderSize,
                  exportVisuals.instructions.count == input.visuals.instructions.count,
                  exportVisuals.customVideoCompositorClass.map({ ObjectIdentifier($0) }) ==
                      input.visuals.customVideoCompositorClass.map({ ObjectIdentifier($0) }),
                  CMTimeCompare(exportVisuals.frameDuration, input.visuals.frameDuration) == 0 else {
                throw CaptionStreamIssue.invalidTimeline
            }
            let sourceVideos = try await input.composition.loadTracks(withMediaType: .video)
            let copiedAudio = try await pictureComposition.loadTracks(withMediaType: .audio)
            for track in copiedAudio {
                guard let mutableTrack = track as? AVCompositionTrack else { throw CaptionStreamIssue.invalidTimeline }
                pictureComposition.removeTrack(mutableTrack)
            }
            let copiedVideos = try await pictureComposition.loadTracks(withMediaType: .video)
            guard !sourceVideos.isEmpty,
                  Set(copiedVideos.map(\.trackID)) == Set(sourceVideos.map(\.trackID)),
                  (try await pictureComposition.loadTracks(withMediaType: .audio)).isEmpty,
                  CMTimeCompare(try await pictureComposition.load(.duration), input.duration) == 0 else {
                throw CaptionStreamIssue.invalidTimeline
            }
            exportVisuals.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            exportVisuals.frameDuration = CMTime(value: CaptionBurnPlan.frameTicks, timescale: Project.timescale)
            if gradedSRGB {
                // A custom static instruction can be collapsed by AVFoundation
                // to one encoded picture for a whole still. The downstream
                // caption renderer may vary at every tick, so conservatively
                // require each frame on this private export-only graph.
                // Keep the clean preview's original non-tweening optimization.
                exportVisuals.instructions = try exportVisuals.instructions.map { raw in
                    guard let instruction = raw as? GradeVideoInstruction else {
                        throw CaptionStreamIssue.invalidTimeline
                    }
                    let copy = GradeVideoInstruction(timeRange: instruction.timeRange,
                        canvasSize: instruction.canvasSize, layers: instruction.layers,
                        dip: instruction.dip, requiresFrameTicks: true)
                    try copy.validate()
                    return copy
                }
            }
            exportVisuals.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            exportVisuals.colorTransferFunction = transfer
            exportVisuals.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
            let picturePreset = highResolution ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
            guard let pictureExport = AVAssetExportSession(asset: pictureComposition, presetName: picturePreset),
                  pictureExport.supportedFileTypes.contains(.mp4) else { throw CaptionStreamIssue.unsupportedVideo }
            pictureExport.videoComposition = exportVisuals
            pictureExport.timeRange = CMTimeRange(start: .zero, duration: input.duration)
            if let prefix = input.debugPicturePrefix {
                // A real, independently encoded video-only prefix; never
                // fabricate an EOF or report a discarded sample as missing.
                try fm.copyItem(at: prefix, to: intermediateURL)
            } else {
                try await pictureExport.export(to: intermediateURL, as: .mp4)
            }
            try Task.checkCancellation()
            let pictureAsset = AVURLAsset(url: intermediateURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let pictureTracks = try await pictureAsset.loadTracks(withMediaType: .video)
            let pictureDuration = try await pictureAsset.load(.duration)
            let tolerance = CMTime(value: CaptionBurnPlan.frameTicks, timescale: Project.timescale)
            guard pictureTracks.count == 1, let pictureTrack = pictureTracks.first else { throw CaptionStreamIssue.invalidTimeline }
            let pictureSize = try await pictureTrack.load(.naturalSize)
            let pictureTransform = try await pictureTrack.load(.preferredTransform)
            nominalFPS = try await pictureTrack.load(.nominalFrameRate)
            let suffixFrameLimit = input.boundedQueuedSuffixRecovery
                ? max(6, CaptionFrameSequence.queuedRecoveryFrameLimit(width: input.overlay.width, height: input.overlay.height))
                : 6
            guard (try await pictureAsset.loadTracks(withMediaType: .audio)).isEmpty,
                  pictureDuration.isNumeric,
                  pictureDuration >= input.duration - CMTimeMultiply(tolerance,multiplier:Int32(suffixFrameLimit)),
                  pictureDuration <= input.duration + tolerance,
                  pictureSize == exportVisuals.renderSize, pictureTransform.isIdentity else {
                throw CaptionStreamIssue.invalidTimeline
            }
            let actualReader = try AVAssetReader(asset: pictureAsset)
            cancellation.register(actualReader)
            actualReader.timeRange = CMTimeRange(start: .zero, duration: input.duration)
            let actualOutput = AVAssetReaderTrackOutput(track: pictureTrack, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: bgra,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
            ])
            actualOutput.alwaysCopiesSampleData = false
            guard actualReader.canAdd(actualOutput) else { throw CaptionStreamIssue.cannotRead }
            actualReader.add(actualOutput)
            reader = actualReader
            videoOutput = actualOutput
            retainedPicture = pictureAsset
        }
        let audioReader: AVAssetReader?
        if audioTracks.isEmpty { audioReader = nil } else {
            let original = try AVAssetReader(asset: input.composition)
            if CMTimeCompare(try await input.composition.load(.duration),input.duration) != 0 {
                original.timeRange = CMTimeRange(start:.zero,duration:input.duration)
            }
            cancellation.register(original)
            audioReader = original
        }

        let audioOutput: AVAssetReaderAudioMixOutput?
        if let audioReader {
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
            guard audioReader.canAdd(output) else { throw CaptionStreamIssue.unsupportedAudio }
            audioReader.add(output)
            audioOutput = output
        } else { audioOutput = nil }
        try Task.checkCancellation()
        let writer = try AVAssetWriter(outputURL: input.destination, fileType: .mp4)
        writer.movieTimeScale = Project.timescale
        var published = false
        defer {
            if let reader, reader.status == .reading { reader.cancelReading() }
            if let audioReader, audioReader.status == .reading { audioReader.cancelReading() }
            if !published {
                if writer.status == .writing { writer.cancelWriting() }
                try? fm.removeItem(at: input.destination)
            }
        }
        let w = input.overlay.width, h = input.overlay.height
        let bitrate = min(45_000_000, max(4_000_000, w * h * 7))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: highResolution ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: w, AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: transfer,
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
        if let reader {
            guard reader.startReading() else { throw reader.error ?? CaptionStreamIssue.cannotRead }
        }
        if let audioReader {
            guard audioReader.startReading() else { throw audioReader.error ?? CaptionStreamIssue.cannotRead }
        }
        try Task.checkCancellation()
        let ci = CIContext(options: [.cacheIntermediates: false])
        guard let color = CGColorSpace(name: gradedSRGB ? CGColorSpace.sRGB : CGColorSpace.itur_709) else { throw CaptionStreamIssue.unsupportedVideo }
        // Bound the output pool. Uniformly color-convert/render even gaps
        // without captions; the same declared SDR input/output path prevents
        // a color flash when transitioning between direct and composited BGRA.
        let renderedLimit = max(2, min(8, (192 * 1024 * 1024) / (w * h * 4)))
        let poolLimit: CFDictionary = [kCVPixelBufferPoolAllocationThresholdKey as String: renderedLimit] as CFDictionary
        guard var cursor = CaptionFrameSequence(durationTicks: input.overlay.durationTicks) else {
            throw CaptionStreamIssue.invalidTimeline
        }
        var pendingVideo: CMSampleBuffer?
        var recoveredFinal: CIImage?
        var pictureReaderEnded = false
        var usedExtendedSuffix = false
        var tailGenerator: AVAssetImageGenerator?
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
            if let reader, reader.status != .reading && reader.status != .completed {
                throw reader.error ?? CaptionStreamIssue.cannotRead
            }
            if let audioReader, audioReader.status != .reading && audioReader.status != .completed {
                throw audioReader.error ?? CaptionStreamIssue.cannotRead
            }
            if input.blackOnly, cursor.isComplete, !videoFinished {
                videoFinished = true
                videoInput.markAsFinished()
            }
            if pendingVideo == nil, recoveredFinal == nil, !videoFinished, let videoOutput, let reader {
                if !pictureReaderEnded { pendingVideo = autoreleasepool { videoOutput.copyNextSampleBuffer() } }
                try Task.checkCancellation()
                if pendingVideo == nil {
                    guard reader.status == .reading || reader.status == .completed else {
                        throw reader.error ?? CaptionStreamIssue.cannotRead
                    }
                    if !pictureReaderEnded && input.boundedQueuedSuffixRecovery {
                        let eofDeadline = ProcessInfo.processInfo.systemUptime + 5
                        while reader.status == .reading {
                            try Task.checkCancellation()
                            guard ProcessInfo.processInfo.systemUptime < eofDeadline else { throw CaptionStreamIssue.stalled }
                            try await Task.sleep(nanoseconds: 5_000_000)
                        }
                        guard reader.status == .completed else { throw reader.error ?? CaptionStreamIssue.cannotRead }
                        if input.debugPicturePrefix != nil, cursor.acceptedCount != 41 {
                            throw CaptionStreamIssue.frameGrid("The forced native prefix was \(cursor.acceptedCount)/\(cursor.frameCount), expected 41.")
                        }
                    }
                    pictureReaderEnded = true
                    let ordinaryTick = cursor.terminalRecoveryTick
                    let recoveryTick = ordinaryTick ?? (input.boundedQueuedSuffixRecovery
                        ? cursor.queuedTerminalRecoveryTick(width: input.overlay.width, height: input.overlay.height) : nil)
                    if let tick = recoveryTick {
                        if ordinaryTick == nil { usedExtendedSuffix = true }
                        // Build 242 proved a missing 75th silent frame. The
                        // native intermediate can omit several terminal
                        // ticks, not just 149/150. Recover only the bounded
                        // suffix from the ORIGINAL graph. Every actualTime
                        // still has to match the next exact tick and no
                        // frame is ever repeated to invent missing content.
                        let time = CMTime(value: tick, timescale: Project.timescale)
                        let generator: AVAssetImageGenerator
                        if let existing = tailGenerator {
                            generator = existing
                        } else {
                            generator = AVAssetImageGenerator(asset: input.composition)
                            generator.videoComposition = input.visuals
                            generator.requestedTimeToleranceBefore = .zero
                            generator.requestedTimeToleranceAfter = .zero
                            tailGenerator = generator
                        }
                        let result = try await withTaskCancellationHandler(operation: {
                            try await generator.image(at: time)
                        }, onCancel: { generator.cancelAllCGImageGeneration() })
                        try Task.checkCancellation()
                        var check = cursor
                        guard result.actualTime.isNumeric, result.actualTime.epoch == 0,
                              check.acceptNative(value: result.actualTime.value, timescale: result.actualTime.timescale) == tick,
                              result.image.width == input.overlay.width, result.image.height == input.overlay.height else {
                            throw CaptionStreamIssue.frameGrid("Exact terminal recovery failed at \(tick)/600; actual \(result.actualTime.value)/\(result.actualTime.timescale).")
                        }
                        recoveredFinal = CIImage(cgImage: result.image)
                    } else {
                        videoFinished = true
                        videoInput.markAsFinished()
                    }
                }
            }
            if pendingAudio == nil, !audioFinished, let audioOutput, let audioReader {
                pendingAudio = autoreleasepool { audioOutput.copyNextSampleBuffer() }
                try Task.checkCancellation()
                if pendingAudio == nil {
                    guard audioReader.status == .reading || audioReader.status == .completed else {
                        throw audioReader.error ?? CaptionStreamIssue.cannotRead
                    }
                    audioFinished = true
                    audioInput?.markAsFinished()
                }
            }
            if videoFinished && audioFinished { break }
            let videoReady = !videoFinished && (input.blackOnly || pendingVideo != nil || recoveredFinal != nil) && videoInput.isReadyForMoreMediaData
            let audioReady = pendingAudio != nil && audioInput?.isReadyForMoreMediaData == true
            let preferAudio: Bool
            if videoReady, audioReady, let a = pendingAudio {
                let v = pendingVideo.map { CMSampleBufferGetOutputPresentationTimeStamp($0) }
                    ?? CMTime(value: cursor.acceptedCount * CaptionBurnPlan.frameTicks, timescale: Project.timescale)
                preferAudio = CMTimeCompare(CMSampleBufferGetOutputPresentationTimeStamp(a), v) <= 0
            } else { preferAudio = audioReady && !videoReady }

            var progress = false
            if videoReady, !preferAudio {
                var next = cursor
                let tick: Int64
                if input.blackOnly {
                    tick = cursor.acceptedCount * CaptionBurnPlan.frameTicks
                    guard next.accept(tick: tick) else { throw CaptionStreamIssue.invalidTimeline }
                } else if recoveredFinal != nil {
                    tick = cursor.acceptedCount * CaptionBurnPlan.frameTicks
                    guard next.accept(tick: tick) else { throw CaptionStreamIssue.invalidTimeline }
                } else {
                    guard let video = pendingVideo else { throw CaptionStreamIssue.cannotRead }
                    let raw = CMSampleBufferGetPresentationTimeStamp(video)
                    let output = CMSampleBufferGetOutputPresentationTimeStamp(video)
                    guard output.isNumeric, output.epoch == 0,
                          let native = next.acceptNative(value: output.value, timescale: output.timescale) else {
                        let expected = cursor.acceptedCount * CaptionBurnPlan.frameTicks
                        throw CaptionStreamIssue.frameGrid("Frame \(cursor.acceptedCount)/\(cursor.frameCount): expected \(expected)/600, raw \(raw.value)/\(raw.timescale), output \(output.value)/\(output.timescale), epoch \(output.epoch), intermediate nominal fps \(nominalFPS), sample duration \(CMSampleBufferGetOutputDuration(video).seconds).")
                    }
                    tick = native
                }
                // Write the exact project tick, never a rounded native
                // representation. Cursor still rejects gaps and duplicates.
                let time = CMTime(value: tick, timescale: Project.timescale)
                let appended: Bool
                do {
                    appended = try autoreleasepool {
                        try appendVideo(pendingVideo, recoveredFinal: recoveredFinal, blackOnly: input.blackOnly, time: time, tick: tick, overlay: input.overlay,
                                        adaptor: adaptor, pool: pool, poolLimit: poolLimit, context: ci, color: color,
                                        transfer: bufferTransfer)
                    }
                } catch {
                    throw writer.error ?? error
                }
                if appended {
                    cursor = next
                    pendingVideo = nil
                    recoveredFinal = nil
                    progress = true
                }
            }
            if !progress, audioReady, let sample = pendingAudio, let track = audioInput {
                let bounded = try boundedTerminalAudio(sample, duration: input.duration, previousEnd: previousAudioEnd)
                let timing = try validateAudio(bounded, duration: input.duration,
                                               previousPTS: previousAudioPTS, previousEnd: previousAudioEnd)
                guard track.append(bounded) else { throw writer.error ?? CaptionStreamIssue.cannotWrite }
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
        guard cursor.isComplete else {
            throw CaptionStreamIssue.frameGrid("Reader ended after \(cursor.acceptedCount) of \(cursor.frameCount) expected frames; nominal fps \(nominalFPS), reader status \(reader?.status.rawValue ?? -1), queued retry \(input.boundedQueuedSuffixRecovery), recovered suffix limit \(input.boundedQueuedSuffixRecovery ? CaptionFrameSequence.queuedRecoveryFrameLimit(width: input.overlay.width, height: input.overlay.height) : 6).")
        }
        guard audioOutput == nil || audioCount > 0 else { throw CaptionStreamIssue.audioTiming("No decoded PCM packets.") }
        let readerDeadline = ProcessInfo.processInfo.systemUptime + 30
        while reader?.status == .reading || audioReader?.status == .reading {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime < readerDeadline else { throw CaptionStreamIssue.stalled }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        if let reader { guard reader.status == .completed else { throw reader.error ?? CaptionStreamIssue.cannotRead } }
        if let audioReader {
            guard audioReader.status == .completed else { throw audioReader.error ?? CaptionStreamIssue.cannotRead }
        }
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
        return usedExtendedSuffix
    }

    /// Returns false only for temporary pool backpressure. Do not advance the
    /// timestamp cursor or remove the pending sample until writer append succeeds.
    private nonisolated static func appendVideo(_ sample: CMSampleBuffer?, recoveredFinal: CIImage? = nil, blackOnly: Bool, time: CMTime, tick: Int64,
                                               overlay: CaptionFrameOverlay, adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                               pool: CVPixelBufferPool, poolLimit: CFDictionary,
                                               context: CIContext, color: CGColorSpace, transfer: CFString) throws -> Bool {
        try Task.checkCancellation()
        let bounds = CGRect(x: 0, y: 0, width: overlay.width, height: overlay.height)
        let frame: CIImage
        if let recoveredFinal {
            guard !blackOnly, sample == nil, recoveredFinal.extent == bounds else { throw CaptionStreamIssue.invalidBuffer }
            frame = recoveredFinal
        } else if let sample {
            guard !blackOnly, CMSampleBufferDataIsReady(sample), CMSampleBufferGetNumSamples(sample) == 1,
                  let source = CMSampleBufferGetImageBuffer(sample),
                  CVPixelBufferGetPixelFormatType(source) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferGetWidth(source) == overlay.width,
                  CVPixelBufferGetHeight(source) == overlay.height else { throw CaptionStreamIssue.invalidBuffer }
            // Do not relabel an already coded graded intermediate; the
            // decoder tags identify its actual color space. Existing
            // neutral 709 path deliberately retains its established route.
            if CFEqual(transfer, kCVImageBufferTransferFunction_sRGB) {
                frame = CIImage(cvPixelBuffer: source)
            } else {
                frame = CIImage(cvPixelBuffer: source, options: [.colorSpace: color])
            }
        } else {
            guard blackOnly else { throw CaptionStreamIssue.invalidBuffer }
            frame = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: bounds)
        }
        var rendered: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, poolLimit, &rendered)
        if status == kCVReturnWouldExceedAllocationThreshold { return false }
        guard status == kCVReturnSuccess, let buffer = rendered else { throw CaptionStreamIssue.invalidBuffer }
        // For no-caption frames the immutable overlay returns the source
        // unchanged. Render it through the same color pipeline regardless.
        let image = try overlay.composite(frame, atTick: tick)
        guard image.extent == bounds else { throw CaptionStreamIssue.invalidBuffer }
        context.render(image, to: buffer, bounds: bounds, colorSpace: color)
        // Tag only the writer-owned output buffer, never a reader's frame.
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, color, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                              kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              transfer, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                              kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        try Task.checkCancellation()
        guard adaptor.append(buffer, withPresentationTime: time) else { throw CaptionStreamIssue.cannotWrite }
        return true
    }

    /// AVAudioMix can return a final untrimmed PCM packet even when the
    /// reader timeRange is exact (native Build 269). Copy only its real
    /// authored prefix, then run the ordinary timestamp/format validator.
    /// No copying on the normal path; no repair of gaps, overlaps or EOF.
    private nonisolated static func boundedTerminalAudio(_ sample: CMSampleBuffer, duration: CMTime,
                                                       previousEnd: CMTime?) throws -> CMSampleBuffer {
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let length = CMSampleBufferGetOutputDuration(sample)
        guard start.isNumeric, length.isNumeric, start + length > duration else { return sample }
        // The range-copy API supports interleaved audio only. Reject any
        // packet with applied trim/timing changes or inconsistent data.
        guard CMSampleBufferDataIsReady(sample),
              let format = CMSampleBufferGetFormatDescription(sample),
              let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return sample }
        let pcm = desc.pointee
        let frames = CMSampleBufferGetNumSamples(sample)
        guard pcm.mFormatID == kAudioFormatLinearPCM, pcm.mSampleRate == 48_000,
              pcm.mChannelsPerFrame == 2, pcm.mBitsPerChannel == 16, pcm.mBytesPerFrame == 4,
              pcm.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              pcm.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0,
              frames > 0, frames <= Int.max / 4, CMSampleBufferGetTotalSampleSize(sample) == frames * 4,
              CMSampleBufferGetPresentationTimeStamp(sample) == start,
              CMSampleBufferGetDuration(sample) == length,
              length == CMTime(value: Int64(frames), timescale: 48_000) else { return sample }
        func frame(_ time: CMTime) -> Int64? {
            guard time.isNumeric, time.epoch == 0 else { return nil }
            let converted = CMTimeConvertScale(time, timescale: 48_000, method: .roundHalfAwayFromZero)
            return converted.isNumeric && converted == time ? converted.value : nil
        }
        guard let first = frame(start), let last = frame(duration) else { return sample }
        let previous = previousEnd.flatMap(frame)
        guard previousEnd == nil || previous != nil,
              let count = RetimedExportCoverage.terminalPCMFrameCount(
                startFrame: first, packetFrames: frames, previousEndFrame: previous, endFrame: last) else { return sample }
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault,
            sampleBuffer: sample, sampleRange: CFRange(location: 0, length: count), sampleBufferOut: &copy)
        guard status == noErr, let copy, CMSampleBufferGetNumSamples(copy) == count,
              CMSampleBufferGetTotalSampleSize(copy) == count * 4,
              CMSampleBufferGetPresentationTimeStamp(copy) == start,
              CMSampleBufferGetOutputPresentationTimeStamp(copy) == start,
              CMSampleBufferGetOutputDuration(copy) == CMTime(value: Int64(count), timescale: 48_000),
              CMSampleBufferGetOutputPresentationTimeStamp(copy) + CMSampleBufferGetOutputDuration(copy) == duration
        else { throw CaptionStreamIssue.audioTiming("Cannot copy exact terminal PCM prefix.") }
        return copy
    }

#if DEBUG
    /// Verify the actual CoreMedia range-copy path using a real fixture
    /// packet, independently of whether AVAudioMix overruns in this run.
    nonisolated static func debugTerminalPCMRange(_ sample: CMSampleBuffer) throws -> Bool {
        let start = CMSampleBufferGetOutputPresentationTimeStamp(sample)
        let frames = CMSampleBufferGetNumSamples(sample)
        guard start.isNumeric, frames >= 2 else { return false }
        let count = frames / 2
        let endpoint = start + CMTime(value: Int64(count), timescale: 48_000)
        let copy = try boundedTerminalAudio(sample, duration: endpoint, previousEnd: start)
        guard CMSampleBufferGetNumSamples(copy) == count else { return false }
        _ = try validateAudio(copy, duration: endpoint, previousPTS: nil, previousEnd: start)
        guard let original = CMSampleBufferGetDataBuffer(sample),
              let prefix = CMSampleBufferGetDataBuffer(copy) else { throw CaptionStreamIssue.unsupportedAudio }
        var expected = Data(count: count * 4)
        var actual = Data(count: count * 4)
        let e = expected.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(original, atOffset: 0, dataLength: count * 4, destination: raw.baseAddress!)
        }
        let a = actual.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(prefix, atOffset: 0, dataLength: count * 4, destination: raw.baseAddress!)
        }
        let overlap = try boundedTerminalAudio(sample, duration: endpoint,
            previousEnd: start + CMTime(value: 1, timescale: 48_000))
        guard e == noErr, a == noErr, expected == actual,
              CMSampleBufferGetNumSamples(sample) == frames,
              CMSampleBufferGetNumSamples(overlap) == frames else {
            throw CaptionStreamIssue.audioTiming("Terminal PCM prefix or overlap exclusion mismatch.")
        }
        return true
    }
#endif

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
              previousEnd.map({ start + oneSample >= $0 }) ?? true else {
            // Preserve the acceptance contract; report the actual clock
            // values rather than treating an opaque timing error as proof
            // of missing source audio or loosening the overlap tolerance.
            func describe(_ time: CMTime?) -> String {
                guard let time else { return "none" }
                return "\(time.value)/\(time.timescale) epoch \(time.epoch)"
            }
            throw CaptionStreamIssue.audioTiming(
                "PCM packet frames \(CMSampleBufferGetNumSamples(sample)); raw \(describe(pts)), "
                + "output \(describe(start)), length \(describe(length)), end \(describe(end)); "
                + "previous raw \(describe(previousPTS)), end \(describe(previousEnd)), "
                + "authored \(describe(duration)).")
        }
        return (pts, end)
    }
}
