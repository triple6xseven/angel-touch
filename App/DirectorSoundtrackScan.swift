// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

struct DirectorSoundtrackSnapshot: Sendable {
    let sourceClip: Clip
    let asset: MediaAsset
    let sourceKey: EvidenceCache.Key
    let evidence: DirectorSoundtrackEvidence
    let audioPasses: Int
}

enum DirectorSoundtrackScanIssue: LocalizedError {
    case unsupported, changed, noAudio, invalidEvidence
    var errorDescription: String? {
        switch self {
        case .unsupported: return "Choose a local forward normal-speed audio clip of at most five minutes."
        case .changed: return "The soundtrack changed. Scan its selected source range again."
        case .noAudio: return "No local audio track overlaps the selected soundtrack range."
        case .invalidEvidence: return "Soundtrack measurements could not be verified."
        }
    }
}

/// Separate source evidence from its proposed montage placement. Reuses the
/// same native AudioEvidence complete 20 ms PCM decoder and BeatAnalyzer as
/// BeatScan; no timeline-mix decode or second audio pass. No persistent media.
@MainActor
enum DirectorSoundtrackScan {
    static func scan(asset: MediaAsset, clip: Clip,
                     progress: MediaScanProgressSink? = nil) async throws -> DirectorSoundtrackSnapshot {
        guard let scope = DirectorSoundtrackScope(asset: asset, clip: clip),
              let url = try? MediaPipeline.mediaURL(for: asset),
              let key = EvidenceCache.key(for: url, assetID: asset.id, startTicks: scope.range.start,
                                          durationTicks: scope.range.duration) else {
            throw DirectorSoundtrackScanIssue.unsupported
        }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try await collect(asset: asset, clip: clip, scope: scope, url: url, key: key, progress: progress)
        }
        let snapshot = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard current(snapshot, asset: asset, clip: clip) else { throw DirectorSoundtrackScanIssue.changed }
        return snapshot
    }

    /// Actual current source and all non-placement clip metadata must match.
    /// Moving the selected audio clip is allowed; trim, speed, gain/envelope,
    /// track, file/asset change or different clip identity invalidate evidence.
    static func current(_ snapshot: DirectorSoundtrackSnapshot, asset: MediaAsset, clip: Clip) -> Bool {
        var original = snapshot.sourceClip
        original.timelineStartTicks = clip.timelineStartTicks
        guard original == clip, asset == snapshot.asset,
              DirectorSoundtrackScope(asset: asset, clip: clip) == snapshot.evidence.scope,
              let url = try? MediaPipeline.mediaURL(for: asset) else { return false }
        return EvidenceCache.key(for: url, assetID: asset.id, startTicks: clip.sourceStartTicks,
                                 durationTicks: clip.sourceDurationTicks) == snapshot.sourceKey
    }

    static func project(_ snapshot: DirectorSoundtrackSnapshot, asset: MediaAsset, clip: Clip,
                        draftPlacementTicks: Int64, appendOriginTicks: Int64 = 0) -> DirectorSoundtrackProjection? {
        guard current(snapshot, asset: asset, clip: clip) else { return nil }
        return snapshot.evidence.project(asset: asset, clip: clip,
                                         draftPlacementTicks: draftPlacementTicks, appendOriginTicks: appendOriginTicks)
    }

    private nonisolated static func collect(asset: MediaAsset, clip: Clip, scope: DirectorSoundtrackScope,
                                            url: URL, key: EvidenceCache.Key,
                                            progress: MediaScanProgressSink?) async throws -> DirectorSoundtrackSnapshot {
        func verify() throws {
            try Task.checkCancellation()
            guard EvidenceCache.key(for: url, assetID: asset.id, startTicks: scope.range.start,
                                    durationTicks: scope.range.duration) == key else { throw DirectorSoundtrackScanIssue.changed }
        }
        try verify()
        let start = CMTime(value: scope.range.start, timescale: Project.timescale)
        let end = CMTime(value: scope.range.end, timescale: Project.timescale)
        let offset = start.seconds
        let duration = CMTime(value: scope.range.duration, timescale: Project.timescale).seconds
        guard CMTimeCompare(CMTime(seconds: offset, preferredTimescale: 600_000), start) == 0,
              CMTimeCompare(CMTime(seconds: offset + duration, preferredTimescale: 600_000), end) == 0 else {
            throw DirectorSoundtrackScanIssue.unsupported
        }
        let source = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        try await withTaskCancellationHandler(operation: {
            let actualDuration = try await source.load(.duration)
            guard actualDuration.isNumeric, actualDuration > .zero, end <= actualDuration else {
                throw DirectorSoundtrackScanIssue.changed
            }
            try Task.checkCancellation()
            guard let audio = try await source.loadTracks(withMediaType: .audio).first else {
                throw DirectorSoundtrackScanIssue.noAudio
            }
            let trackRange = try await audio.load(.timeRange)
            let overlap = CMTimeRangeGetIntersection(CMTimeRange(start: start, end: end), otherRange: trackRange)
            guard overlap.isValid, overlap.start.isNumeric, overlap.duration.isNumeric, overlap.duration > .zero else {
                throw DirectorSoundtrackScanIssue.noAudio
            }
        }, onCancel: { source.cancelLoading() })
        try verify()
        let samples = try await AudioEvidence.beatSamples(url: url, start: offset, duration: duration, progress: progress)
        try verify()
        progress?(MediaScanProgress(title: "Verifying soundtrack observations"))
        guard let evidence = DirectorSoundtrackEvidence(scope: scope, samples: samples) else {
            throw DirectorSoundtrackScanIssue.invalidEvidence
        }
        try verify()
        return DirectorSoundtrackSnapshot(sourceClip: clip, asset: asset, sourceKey: key,
                                         evidence: evidence, audioPasses: 1)
    }
}
