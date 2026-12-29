import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreVideo
import EditingCore

/// High-resolution iOS 18 export using explicit output dimensions rather
/// than a preset that can silently choose a smaller frame. One sample per
/// stream in flight; no frame array or temporary flattened movie.
enum ExactHEVCExporter {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private final class Job: @unchecked Sendable {
        let asset: AVAsset
        let composition: AVVideoComposition
        let audioMix: AVAudioMix?
        let timePitch: AVAudioTimePitchAlgorithm?
        let duration: CMTime
        let size: CanvasResolution
        let destination: URL
        init(asset: AVAsset, composition: AVVideoComposition, audioMix: AVAudioMix?, timePitch: AVAudioTimePitchAlgorithm?, duration: CMTime,
             size: CanvasResolution, destination: URL) {
            self.asset = asset; self.composition = composition; self.audioMix = audioMix; self.timePitch = timePitch; self.duration = duration
            self.size = size; self.destination = destination
        }
    }

    @MainActor
    static func export(asset: AVAsset, composition: AVVideoComposition, audioMix: AVAudioMix? = nil,
                       timePitch: AVAudioTimePitchAlgorithm? = nil, duration: CMTime,
                       size: CanvasResolution, to destination: URL) async throws {
        let job = Job(asset: asset, composition: composition, audioMix: audioMix, timePitch: timePitch, duration: duration, size: size, destination: destination)
        let worker = Task.detached(priority: .userInitiated) { try await encode(job) }
        try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private static func encode(_ job: Job) async throws {
        try Task.checkCancellation()
        let reader = try AVAssetReader(asset: job.asset)
        let writer = try AVAssetWriter(outputURL: job.destination, fileType: .mp4)
        let videoTracks = try await job.asset.loadTracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { throw Failure(detail: "No video to render.") }
        let video = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        video.videoComposition = job.composition
        video.alwaysCopiesSampleData = false
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: job.size.width, AVVideoHeightKey: job.size.height
        ]
        guard reader.canAdd(video), writer.canApply(outputSettings: videoSettings, forMediaType: .video)
        else { throw Failure(detail: "Exact HEVC render configuration is unsupported on this device.") }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw Failure(detail: "HEVC encoder input is unavailable.") }
        reader.add(video); writer.add(videoInput)

        var audio: AVAssetReaderAudioMixOutput?
        var audioInput: AVAssetWriterInput?
        let audioTracks = try await job.asset.loadTracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let pcm: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
            ]
            let output = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: pcm)
            output.audioMix = job.audioMix
            if let timePitch = job.timePitch { output.audioTimePitchAlgorithm = timePitch }
            output.alwaysCopiesSampleData = false
            let aac: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
            ]
            guard reader.canAdd(output), writer.canApply(outputSettings: aac, forMediaType: .audio)
            else { throw Failure(detail: "Audio could not be preserved in the high-resolution render.") }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac)
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw Failure(detail: "AAC encoder input is unavailable.") }
            reader.add(output); writer.add(input)
            audio = output; audioInput = input
        }
        try Task.checkCancellation()
        guard writer.startWriting() else { throw writer.error ?? Failure(detail: "HEVC encoder could not start.") }
        var finished = false
        defer {
            if !finished {
                if reader.status == .reading { reader.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
            }
        }
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Source decoder could not start.") }
        // Alternating ready inputs keeps audio/video interleaved. The worker
        // is not on the editor actor; cancellation is checked between frames.
        try await withTaskCancellationHandler(operation: {
            var videoDone = false, audioDone = audio == nil
            var lastProgress = Date()
            while !videoDone || !audioDone {
                try Task.checkCancellation()
                guard writer.status == .writing, reader.status != .failed, reader.status != .cancelled else {
                    throw writer.error ?? reader.error ?? Failure(detail: "High-resolution render stopped unexpectedly.")
                }
                var progressed = false
                if !videoDone, videoInput.isReadyForMoreMediaData {
                    if let sample = video.copyNextSampleBuffer() {
                        guard let frame = CMSampleBufferGetImageBuffer(sample),
                              CVPixelBufferGetWidth(frame) == job.size.width,
                              CVPixelBufferGetHeight(frame) == job.size.height,
                              videoInput.append(sample) else {
                            throw writer.error ?? Failure(detail: "The decoded render frame did not match the requested resolution.")
                        }
                    } else {
                        guard reader.status != .failed else { throw reader.error ?? Failure(detail: "Video decode failed.") }
                        videoInput.markAsFinished(); videoDone = true
                    }
                    progressed = true
                }
                if !audioDone, let audio, let audioInput, audioInput.isReadyForMoreMediaData {
                    if let sample = audio.copyNextSampleBuffer() {
                        guard audioInput.append(sample) else { throw writer.error ?? Failure(detail: "Audio encode failed.") }
                    } else {
                        guard reader.status != .failed else { throw reader.error ?? Failure(detail: "Audio decode failed.") }
                        audioInput.markAsFinished(); audioDone = true
                    }
                    progressed = true
                }
                if progressed { lastProgress = Date() }
                else {
                    guard Date().timeIntervalSince(lastProgress) < 60 else {
                        throw Failure(detail: "Encoder stopped making progress. Choose a lower canvas resolution.")
                    }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            try Task.checkCancellation()
            writer.endSession(atSourceTime: job.duration)
            await writer.finishWriting()
            try Task.checkCancellation()
            guard writer.status == .completed, reader.status == .completed else {
                throw writer.error ?? reader.error ?? Failure(detail: "High-resolution export did not finish.")
            }
        }, onCancel: {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        })
        finished = true
    }
}
