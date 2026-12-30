// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

enum QuickOutputKind: String, CaseIterable {
    case audio, frame
    var filename: String { self == .audio ? "Angel-Timeline.m4a" : "Angel-Frame.png" }
    var name: String { self == .audio ? "Timeline audio · M4A" : "Clean frame · PNG" }
    var icon: String { self == .audio ? "waveform" : "photo" }
}

struct QuickOutputReceipt: Identifiable {
    let kind: QuickOutputKind
    let url: URL
    let detail: String
    var id: URL { url }
}

enum QuickOutputIssue: LocalizedError {
    case noAudio, invalidTime, existingDestination, cannotRender, wrongResult, wrongAudioResult(String)
    var errorDescription: String? {
        switch self {
        case .noAudio: return "This timeline contains no usable audio."
        case .invalidTime: return "Pause and scrub to a valid timeline frame."
        case .existingDestination: return "An output with this filename already exists."
        case .cannotRender: return "This device could not create the requested quick output."
        case .wrongResult: return "The exported file did not match the requested audio or picture."
        case .wrongAudioResult(let detail): return "The exported audio did not match the timeline. " + detail
        }
    }
}

/// Quick attachments are separate, non-destructive outputs. Use the same
/// prepared composition and native audio mix as playback; never capture the
/// app UI or run OCR/transcription as a side effect of export.
@MainActor
enum QuickOutput {
    static func audio(_ prepared: PreparedMedia, durationTicks: Int64, to destination: URL) async throws -> QuickOutputReceipt {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "m4a",
              !FileManager.default.fileExists(atPath: destination.path) else { throw QuickOutputIssue.existingDestination }
        guard durationTicks > 0 else { throw QuickOutputIssue.invalidTime }
        let item = prepared.makePlayerItem()
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw QuickOutputIssue.noAudio }
        let duration = CMTime(value: durationTicks, timescale: Project.timescale)
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: destination) } }
        try Task.checkCancellation()
        if let pitch = prepared.timePitch {
            // The native spectral M4A preset returned 5.111875 s for a
            // five-second timeline. Encode the actual mixed PCM directly
            // instead of accepting an enlarged container or shortening audio.
            try await TimelinePCMExport.audio(asset: item.asset, mix: item.audioMix,
                                              pitch: pitch, duration: duration, to: destination)
        } else {
            guard let session = AVAssetExportSession(asset: item.asset, presetName: AVAssetExportPresetAppleM4A),
                  session.supportedFileTypes.contains(.m4a) else { throw QuickOutputIssue.cannotRender }
            session.audioMix = item.audioMix
            session.timeRange = CMTimeRange(start: .zero, duration: duration)
            try await session.export(to: destination, as: .m4a)
        }
        try Task.checkCancellation()
        let out = AVURLAsset(url: destination, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let actual = try await out.load(.duration)
        // M4A packet rounding is allowed, but do not claim the timeline is
        // intact if AVFoundation omitted a substantial silent tail.
        let audioTracks = try await out.loadTracks(withMediaType: .audio)
        let videoTracks = try await out.loadTracks(withMediaType: .video)
        guard audioTracks.count == 1, videoTracks.isEmpty,
              actual.isNumeric, abs(actual.seconds - duration.seconds) <= 0.065 else {
            var ranges: [String] = []
            for track in audioTracks {
                let range = try await track.load(.timeRange)
                ranges.append("\(range.start.value)/\(range.start.timescale)+\(range.duration.value)/\(range.duration.timescale)")
            }
            throw QuickOutputIssue.wrongAudioResult(
                "Expected \(duration.value)/\(duration.timescale), observed \(actual.value)/\(actual.timescale), audio tracks \(audioTracks.count), video tracks \(videoTracks.count), audio ranges \(ranges).")
        }
        try Task.checkCancellation()
        finished = true
        return QuickOutputReceipt(kind: .audio, url: destination, detail: String(format: "%.2f s", actual.seconds))
    }

    static func frame(_ prepared: PreparedMedia, requestedTick: Int64, durationTicks: Int64,
                      to destination: URL) async throws -> QuickOutputReceipt {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "png",
              !FileManager.default.fileExists(atPath: destination.path) else { throw QuickOutputIssue.existingDestination }
        guard durationTicks > 0, requestedTick >= 0, requestedTick <= durationTicks else {
            throw QuickOutputIssue.invalidTime
        }
        // The last valid frame precedes the half-open endpoint. Use one real
        // 30fps grid position, including when paused exactly at the end.
        let tick = min(requestedTick, durationTicks - 1) / CaptionBurnPlan.frameTicks * CaptionBurnPlan.frameTicks
        let time = CMTime(value: tick, timescale: Project.timescale)
        let item = prepared.makePlayerItem()
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = item.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        try Task.checkCancellation()
        let result = try await withTaskCancellationHandler(operation: {
            try await generator.image(at: time)
        }, onCancel: { generator.cancelAllCGImageGeneration() })
        try Task.checkCancellation()
        guard result.actualTime.isNumeric, abs(result.actualTime.seconds - time.seconds) <= 0.001,
              result.image.width > 0, result.image.height > 0,
              max(result.image.width, result.image.height) <= 1920 else { throw QuickOutputIssue.wrongResult }
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(at: destination) } }
        guard let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw QuickOutputIssue.cannotRender }
        CGImageDestinationAddImage(writer, result.image, nil)
        guard CGImageDestinationFinalize(writer),
              let src = CGImageSourceCreateWithURL(destination as CFURL, nil),
              let verified = CGImageSourceCreateImageAtIndex(src, 0, nil),
              verified.width == result.image.width, verified.height == result.image.height else {
            throw QuickOutputIssue.wrongResult
        }
        try Task.checkCancellation()
        finished = true
        return QuickOutputReceipt(kind: .frame, url: destination,
            detail: String(format: "%.2f s · %d × %d", time.seconds, verified.width, verified.height))
    }
}
