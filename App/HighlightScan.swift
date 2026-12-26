// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

private enum HighlightScanIssue: LocalizedError {
    case wrongAsset, invalidRange, tooLong, missingVideo, missingFile, reverse
    var errorDescription: String? {
        switch self {
        case .wrongAsset: return "Select a recorded video to scan for highlights."
        case .invalidRange: return "The selected source range is invalid or no longer exists."
        case .tooLong: return "Highlight scanning is limited to 15 minutes at a time. Split the recording and select a shorter clip."
        case .missingVideo: return "The selected file has no video track."
        case .missingFile: return "The original recording is no longer available."
        case .reverse: return "Select a forward-playing clip to scan for highlights."
        }
    }
}

/// Local, opt-in gameplay-highlight suggestions. Two independent observed
/// cues must corroborate each other. It does NOT identify kills or know a
/// game's score; menus and unrelated simultaneous changes can also rank.
@MainActor
enum HighlightScan {
    /// The returned windows are in seconds RELATIVE TO clip.sourceStartTicks,
    /// not the underlying file start and not the clip's timeline position.
    /// No source files, clips, preferences or project history are modified.
    static func scan(asset: MediaAsset, clip: Clip) async throws -> [HighlightSuggestion] {
        guard asset.id == clip.assetID, asset.kind == .video else { throw HighlightScanIssue.wrongAsset }
        guard !clip.reversed else { throw HighlightScanIssue.reverse }
        let start = clip.sourceStartTicks
        let duration = clip.sourceDurationTicks
        guard start >= 0, duration > 0 else { throw HighlightScanIssue.invalidRange }
        let (end, overflow) = start.addingReportingOverflow(duration)
        guard !overflow, end <= asset.durationTicks else { throw HighlightScanIssue.invalidRange }
        guard duration <= Int64(Project.timescale) * 900 else { throw HighlightScanIssue.tooLong }

        let url = try MediaPipeline.mediaURL(for: asset)
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true
        else { throw HighlightScanIssue.missingFile }

        try Task.checkCancellation()
        return try await collect(url: url, start: start, duration: duration, end: end)
    }

    // The full media inspection and ranking stay off the UI actor. Sequential
    // audio-first collection avoids simultaneous decode pressure on phones
    // and saves video decoding entirely if no audio samples are present.
    private nonisolated static func collect(url: URL, start: Int64, duration: Int64,
                                            end: Int64) async throws -> [HighlightSuggestion] {
        try Task.checkCancellation()
        let requestedStart = CMTime(value: start, timescale: Project.timescale)
        let requestedEnd = CMTime(value: end, timescale: Project.timescale)
        let offset = requestedStart.seconds
        let seconds = CMTime(value: duration, timescale: Project.timescale).seconds
        // Native evidence adapters use seconds at a higher-resolution clock.
        // Confirm the conversion still denotes these exact project ticks
        // rather than silently rounding a pathological timestamp.
        let scanStart = CMTime(seconds: offset, preferredTimescale: 600_000)
        let scanEnd = CMTime(seconds: offset + seconds, preferredTimescale: 600_000)
        guard scanStart.isNumeric, scanEnd.isNumeric,
              CMTimeCompare(scanStart, requestedStart) == 0,
              CMTimeCompare(scanEnd, requestedEnd) == 0
        else { throw HighlightScanIssue.invalidRange }
        try await validateSource(url: url, requestedEnd: requestedEnd)
        try Task.checkCancellation()

        let audio = try await AudioEvidence.samples(url: url, start: offset, duration: seconds)
        try Task.checkCancellation()
        guard audio.contains(where: {
            $0.time.isFinite && $0.time >= 0 && $0.time < seconds &&
            ($0.audioRMS.map { $0.isFinite && $0 > 0 && $0 <= 1 } ?? false)
        }) else { return [] } // No usable sound; motion alone cannot qualify.
        let video = try await VideoEvidence.samples(url: url, start: offset, duration: seconds)
        try Task.checkCancellation()
        // Accept only the declared evidence channel from each native adapter.
        // This keeps OCR/text absent until a real independently validated text
        // source exists; it must never be inferred from audio or motion scores.
        let observations = audio.map { HighlightSample(time: $0.time, audioRMS: $0.audioRMS) } +
                           video.map { HighlightSample(time: $0.time, sceneActivity: $0.sceneActivity) }
        let result = HighlightRanker.suggestions(from: observations, duration: seconds)
        try Task.checkCancellation()
        return result
    }

    private nonisolated static func validateSource(url: URL, requestedEnd: CMTime) async throws {
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let actualDuration = try await source.load(.duration)
            guard actualDuration.isNumeric, actualDuration > .zero, requestedEnd <= actualDuration
            else { throw HighlightScanIssue.invalidRange }
            try Task.checkCancellation()
            guard !(try await source.loadTracks(withMediaType: .video)).isEmpty else {
                throw HighlightScanIssue.missingVideo
            }
            try Task.checkCancellation()
        }, onCancel: { source.cancelLoading() })
    }
}
