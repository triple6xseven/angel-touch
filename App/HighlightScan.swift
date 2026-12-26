// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

private enum HighlightScanIssue: LocalizedError {
    case wrongAsset, invalidRange, tooLong, missingVideo, missingFile, reverse
    case sourceChanged, unverifiedSource, invalidEvidence
    var errorDescription: String? {
        switch self {
        case .wrongAsset: return "Select a recorded video to scan for highlights."
        case .invalidRange: return "The selected source range is invalid or no longer exists."
        case .tooLong: return "Highlight scanning is limited to 15 minutes at a time. Split the recording and select a shorter clip."
        case .missingVideo: return "The selected file has no video track."
        case .missingFile: return "The original recording is no longer available."
        case .reverse: return "Select a forward-playing clip to scan for highlights."
        case .sourceChanged: return "The recording changed during analysis. Try scanning it again."
        case .unverifiedSource: return "The staged recording could not be verified. Import it again before scanning."
        case .invalidEvidence: return "The recording's analysis data could not be validated."
        }
    }
}

/// Local, opt-in analysis of a selected source interval. One reusable tape
/// of native sound and motion observations feeds separate editing policies.
/// It does NOT identify kills or know a game's score; menus and unrelated
/// simultaneous changes can also rank highly.
@MainActor
enum HighlightScan {
    struct ScanResult: Sendable {
        let suggestions: [HighlightSuggestion]
        /// True only when a validated tape was loaded for this exact source key.
        let cacheHit: Bool
        let observationCount: Int
    }

    /// Retain the original highlight-only API for callers and diagnostics.
    static func scan(asset: MediaAsset, clip: Clip) async throws -> [HighlightSuggestion] {
        let result = try await suggest(asset: asset, clip: clip, profile: .highlights)
        return result.suggestions
    }

    /// Windows are in seconds RELATIVE TO clip.sourceStartTicks, not the
    /// underlying file start and not the clip's timeline position. Both
    /// profiles produce proposed KEEP windows. For removeSilence, an empty
    /// result means no qualifying edit; the original clip stays intact.
    static func suggest(asset: MediaAsset, clip: Clip, profile: EditingProfile) async throws -> ScanResult {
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
        return try await collect(url: url, assetID: asset.id, start: start, duration: duration,
                                 end: end, profile: profile)
    }

    // Full media inspection and ranking stay off the UI actor. Sequential
    // collection avoids simultaneous decoder pressure on phones. Both
    // channels are collected even if one is unavailable: nil is not silence,
    // inactivity, or fabricated evidence.
    private nonisolated static func collect(url: URL, assetID: UUID, start: Int64, duration: Int64,
                                            end: Int64, profile: EditingProfile) async throws -> ScanResult {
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
        func currentKey() -> EvidenceCache.Key? {
            EvidenceCache.key(for: url, assetID: assetID, startTicks: start, durationTicks: duration)
        }
        guard let key = currentKey() else { throw HighlightScanIssue.unverifiedSource }
        func verifyUnchanged() throws {
            try Task.checkCancellation()
            guard currentKey() == key else { throw HighlightScanIssue.sourceChanged }
        }

        try await validateSource(url: url, requestedEnd: requestedEnd)
        try verifyUnchanged()
        let cached = await EvidenceCache.shared.load(key)
        try verifyUnchanged()
        if let tape = cached, tape.duration == seconds {
            let observations = tape.samples
            // This sampling version has no OCR adapter and always completes a
            // video pass before publishing. Reject structurally valid but
            // incompatible cached tapes rather than accepting fabricated cues.
            if !observations.isEmpty, observations.allSatisfy({
                $0.textEvidence == nil && !($0.audioRMS != nil && $0.sceneActivity != nil)
            }) {
                let result = makeResult(from: tape, observations: observations, profile: profile, cacheHit: true)
                try verifyUnchanged()
                return result
            }
        }

        let audio = try await AudioEvidence.samples(url: url, start: offset, duration: seconds)
        try verifyUnchanged()
        let video = try await VideoEvidence.samples(url: url, start: offset, duration: seconds)
        try verifyUnchanged()
        // Accept only the declared evidence channel from each native adapter.
        // No OCR/text source is present; never infer one from movement or sound.
        // Retain zero-valued measurements and missing observations distinctly;
        // a genuinely silent audio track and an absent audio track differ.
        let observations = audio.map { HighlightSample(time: $0.time, audioRMS: $0.audioRMS) } +
                           video.map { HighlightSample(time: $0.time, sceneActivity: $0.sceneActivity) }
        guard let tape = EvidenceTape(duration: seconds, samples: observations) else {
            throw HighlightScanIssue.invalidEvidence
        }
        let result = makeResult(from: tape, observations: observations, profile: profile, cacheHit: false)
        // Do not store partial data, data from another source identity, or an
        // analysis cancelled before publication. The actor checks cancellation
        // again before committing its entry.
        try verifyUnchanged()
        await EvidenceCache.shared.store(tape, for: key)
        try verifyUnchanged()
        return result
    }

    private nonisolated static func makeResult(from tape: EvidenceTape, observations: [HighlightSample],
                                                profile: EditingProfile, cacheHit: Bool) -> ScanResult {
        let suggestions: [HighlightSuggestion]
        switch profile {
        case .highlights:
            suggestions = HighlightRanker.suggestions(from: observations, duration: tape.duration)
        case .removeSilence:
            suggestions = PacingPlanner.suggestions(from: tape)
        }
        return ScanResult(suggestions: suggestions, cacheHit: cacheHit, observationCount: observations.count)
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
