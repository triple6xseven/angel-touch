// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

private enum BeatScanIssue: LocalizedError {
    case wrongAsset, reverse, invalidRange, tooLong, missingFile, unverifiedSource
    case sourceChanged, noAudioTrack, noAudioInRange, noAudioSamples, invalidEvidence

    var errorDescription: String? {
        switch self {
        case .wrongAsset: return "Select an audio or video clip to look for beats."
        case .reverse: return "Beat guides require a forward-playing clip."
        case .invalidRange: return "The selected source range is invalid or no longer exists."
        case .tooLong: return "Beat scanning is limited to 5 minutes at a time. Split the recording and select a shorter clip."
        case .missingFile: return "The original media file is no longer available."
        case .unverifiedSource: return "The staged recording could not be verified. Import it again before scanning."
        case .sourceChanged: return "The recording changed during beat analysis. Try scanning it again."
        case .noAudioTrack: return "This recording has no audio track to analyze."
        case .noAudioInRange: return "The first audio track has no samples in this source interval."
        case .noAudioSamples: return "No complete audio measurements were available in this interval."
        case .invalidEvidence: return "The beat analysis data could not be validated."
        }
    }
}

/// Opt-in local beat guide for an existing recording. Uses the first source
/// audio track, not a timeline mix. No recorded audio, beat data, cache files,
/// project edits or generated music are written by this scanner.
@MainActor
enum BeatScan {
    struct Result: Sendable {
        /// nil means measurements were available but did not support a stable
        /// guide. It does not imply a silent track or missing audio media.
        let guide: BeatGuide?
        let observationCount: Int
        let sourceKey: EvidenceCache.Key
        let sourceClip: Clip
        let assetKind: MediaAsset.Kind

        var assetID: UUID { sourceClip.assetID }
    }

    static func analyze(asset: MediaAsset, clip: Clip, progress: MediaScanProgressSink? = nil) async throws -> Result {
        guard asset.id == clip.assetID, asset.kind == .audio || asset.kind == .video else {
            throw BeatScanIssue.wrongAsset
        }
        guard !clip.reversed else { throw BeatScanIssue.reverse }
        guard let end = sourceEnd(clip, duration: asset.durationTicks) else { throw BeatScanIssue.invalidRange }
        guard clip.sourceDurationTicks <= Int64(Project.timescale) * 300 else { throw BeatScanIssue.tooLong }
        let url = try MediaPipeline.mediaURL(for: asset)
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { throw BeatScanIssue.missingFile }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await collect(url: url, clip: clip, assetKind: asset.kind, end: end, progress: progress)
        }
        let result = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard EvidenceCache.key(for: url, assetID: clip.assetID, startTicks: clip.sourceStartTicks,
                                durationTicks: clip.sourceDurationTicks) == result.sourceKey else {
            throw BeatScanIssue.sourceChanged
        }
        return result
    }

    /// A result belongs to this exact selected clip/source identity. A nil
    /// guide can still be checked using its snapshot. Invalidate conservatively
    /// after a clip edit (including moving it, since beat markers map to timeline
    /// positions), replacement, reversal, or trimming. No media decoding here.
    static func isCurrent(_ result: Result, project: Project) -> Bool {
        guard let clip = project.clips.first(where: { $0.id == result.sourceClip.id }),
              clip == result.sourceClip, !clip.reversed,
              let asset = project.assets.first(where: { $0.id == clip.assetID }),
              asset.kind == result.assetKind, asset.kind == .audio || asset.kind == .video,
              sourceEnd(clip, duration: asset.durationTicks) != nil,
              clip.sourceDurationTicks <= Int64(Project.timescale) * 300,
              let url = try? MediaPipeline.mediaURL(for: asset),
              let key = EvidenceCache.key(for: url, assetID: asset.id, startTicks: clip.sourceStartTicks,
                                          durationTicks: clip.sourceDurationTicks) else { return false }
        if let guide = result.guide, guide.sourceClip != clip { return false }
        return key == result.sourceKey
    }

    private nonisolated static func sourceEnd(_ clip: Clip, duration: Int64) -> Int64? {
        guard clip.sourceStartTicks >= 0, clip.sourceDurationTicks > 0 else { return nil }
        let (end, overflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        return !overflow && end <= duration ? end : nil
    }

    private nonisolated static func collect(url: URL, clip: Clip, assetKind: MediaAsset.Kind,
                                            end: Int64, progress: MediaScanProgressSink?) async throws -> Result {
        try Task.checkCancellation()
        let start = CMTime(value: clip.sourceStartTicks, timescale: Project.timescale)
        let until = CMTime(value: end, timescale: Project.timescale)
        let offset = start.seconds
        let seconds = CMTime(value: clip.sourceDurationTicks, timescale: Project.timescale).seconds
        // The native energy adapter currently takes seconds and uses a 600kHz
        // rational clock. Refuse timestamps that cannot be represented as the
        // exact original range at that clock rather than move a beat across it.
        let scanStart = CMTime(seconds: offset, preferredTimescale: 600_000)
        let scanEnd = CMTime(seconds: offset + seconds, preferredTimescale: 600_000)
        guard scanStart.isNumeric, scanEnd.isNumeric,
              CMTimeCompare(scanStart, start) == 0, CMTimeCompare(scanEnd, until) == 0 else {
            throw BeatScanIssue.invalidRange
        }
        func currentKey() -> EvidenceCache.Key? {
            EvidenceCache.key(for: url, assetID: clip.assetID, startTicks: clip.sourceStartTicks,
                              durationTicks: clip.sourceDurationTicks)
        }
        guard let key = currentKey() else { throw BeatScanIssue.unverifiedSource }
        func verifyUnchanged() throws {
            try Task.checkCancellation()
            guard currentKey() == key else { throw BeatScanIssue.sourceChanged }
        }

        try await validateSource(url: url, start: start, end: until)
        try verifyUnchanged()
        let samples = try await AudioEvidence.beatSamples(url: url, start: offset, duration: seconds, progress: progress)
        try verifyUnchanged()
        guard !samples.isEmpty else { throw BeatScanIssue.noAudioSamples }
        // Compute the exact bin limit in source ticks, not floating-point
        // ceil(seconds/0.02), which can overshoot at a bin-aligned boundary.
        // At this project's 600Hz clock a 20ms bin is 12 ticks, so the exact
        // 300s cap is 15,000 bins. Unknown/partial bins must be omitted.
        let binTicks = Int64(Project.timescale) / 50
        guard binTicks > 0, Int64(Project.timescale) % 50 == 0 else { throw BeatScanIssue.invalidEvidence }
        let maximumBins = (clip.sourceDurationTicks + binTicks - 1) / binTicks
        guard samples.count <= 15_000, Int64(samples.count) <= maximumBins else {
            throw BeatScanIssue.invalidEvidence
        }
        var previous: Double?
        for sample in samples {
            guard sample.time.isFinite, sample.time >= 0, sample.time < seconds,
                  previous.map({ sample.time > $0 }) ?? true,
                  sample.sceneActivity == nil, sample.textEvidence == nil,
                  let rms = sample.audioRMS, rms.isFinite, (0...1).contains(rms) else {
                throw BeatScanIssue.invalidEvidence
            }
            previous = sample.time
        }
        try verifyUnchanged()
        progress?(MediaScanProgress(title: "Verifying beat markers"))
        let analysis = BeatAnalyzer.analyze(samples: samples, duration: seconds)
        let guide: BeatGuide?
        if !analysis.markers.isEmpty {
            guard let mapped = BeatGuide(analysis: analysis, sourceClip: clip) else {
                throw BeatScanIssue.invalidEvidence
            }
            guide = mapped
        } else {
            guide = nil
        }
        try verifyUnchanged()
        return Result(guide: guide, observationCount: samples.count,
                      sourceKey: key, sourceClip: clip, assetKind: assetKind)
    }

    private nonisolated static func validateSource(url: URL, start: CMTime, end: CMTime) async throws {
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            let duration = try await source.load(.duration)
            guard duration.isNumeric, duration > .zero, end <= duration else {
                throw BeatScanIssue.invalidRange
            }
            try Task.checkCancellation()
            guard let audio = try await source.loadTracks(withMediaType: .audio).first else {
                throw BeatScanIssue.noAudioTrack
            }
            let trackRange = try await audio.load(.timeRange)
            let selected = CMTimeRangeGetIntersection(CMTimeRange(start: start, end: end), otherRange: trackRange)
            guard selected.isValid, selected.start.isNumeric, selected.duration.isNumeric,
                  selected.duration > .zero else { throw BeatScanIssue.noAudioInRange }
            try Task.checkCancellation()
        }, onCancel: { source.cancelLoading() })
    }
}
