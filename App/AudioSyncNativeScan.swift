// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import EditingCore

/// Uses the single host scan lane and existing local first-track reader.
/// This adapter owns no UI, project edits, cache writes or background lease.
@MainActor
enum AudioSyncNativeScan {
    enum Issue: Error { case unverifiedSource, sourceChanged, invalidRange, noAudioEvidence, staleReview, noSuggestion }
    struct BoundSource: Sendable {
        let selection: AudioSyncReview.Selection
        let url: URL
        let key: EvidenceCache.Key

        nonisolated func unchanged() -> Bool {
            guard let fresh=EvidenceCache.key(for:url,assetID:selection.asset.id,
                startTicks:selection.startTicks,durationTicks:selection.durationTicks) else { return false }
            return fresh==key
        }
    }
    struct Result: Sendable {
        let review: AudioSyncReview
        let suggestion: AudioSyncSuggestion.Result
        let reference: BoundSource
        let candidate: BoundSource
        let referenceObservedBins: Int
        let candidateObservedBins: Int
    }

    static func analyze(_ review:AudioSyncReview,progress:MediaScanProgressSink?=nil) async throws -> Result {
        try Task.checkCancellation()
        func bind(_ s:AudioSyncReview.Selection) throws -> BoundSource {
            let url=try MediaPipeline.mediaURL(for:s.asset)
            guard let key=EvidenceCache.key(for:url,assetID:s.asset.id,
                startTicks:s.startTicks,durationTicks:s.durationTicks) else { throw Issue.unverifiedSource }
            return .init(selection:s,url:url,key:key)
        }
        // Capture both before either async read. A changed reference during
        // candidate decode (or vice versa) must invalidate the pair.
        let a=try bind(review.reference),b=try bind(review.candidate)
        let worker=Task.detached(priority:.userInitiated) {
            try await collect(review:review,a:a,b:b,progress:progress)
        }
        let value=try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel() })
        try Task.checkCancellation()
        guard a.unchanged(),b.unchanged() else { throw Issue.sourceChanged }
        return value
    }

    static func isCurrent(_ result:Result,project:Project,context:AudioSyncReview.Context) -> Bool {
        result.review.matches(project:project,context:context) &&
        result.reference.unchanged() && result.candidate.unchanged()
    }

    /// Never re-associate a bare proposal with another review/request.
    static func placement(_ result:Result,project:Project,context:AudioSyncReview.Context) throws -> AudioSyncReview.Placement {
        try Task.checkCancellation()
        guard isCurrent(result,project:project,context:context) else { throw Issue.staleReview }
        guard case let .proposal(proposal)=result.suggestion else { throw Issue.noSuggestion }
        return try result.review.placement(proposal,project:project,context:context)
    }

    private nonisolated static func collect(review:AudioSyncReview,a:BoundSource,b:BoundSource,
                                           progress:MediaScanProgressSink?) async throws -> Result {
        func verify() throws {
            try Task.checkCancellation()
            guard a.unchanged(),b.unchanged() else { throw Issue.sourceChanged }
        }
        try verify()
        progress?(MediaScanProgress(title:"Reading reference audio"))
        let reference=try await read(a,progress:progress)
        try verify()
        progress?(MediaScanProgress(title:"Reading candidate audio"))
        let candidate=try await read(b,progress:progress)
        try verify()
        progress?(MediaScanProgress(title:"Matching audio energy windows"))
        let suggestion=try AudioSyncSuggestion.analyze(reference:reference,candidate:candidate)
        try verify()
        return .init(review:review,suggestion:suggestion,reference:a,candidate:b,
                     referenceObservedBins:reference.bins.compactMap{$0}.count,
                     candidateObservedBins:candidate.bins.compactMap{$0}.count)
    }

    private nonisolated static func read(_ bound:BoundSource,progress:MediaScanProgressSink?) async throws -> AudioSyncScan {
        let s=bound.selection
        try Task.checkCancellation()
        let start=CMTime(value:s.startTicks,timescale:Project.timescale)
        let duration=CMTime(value:s.durationTicks,timescale:Project.timescale)
        let end=CMTimeAdd(start,duration)
        let offset=start.seconds,seconds=duration.seconds
        guard end.isNumeric,CMTimeCompare(CMTime(seconds:offset,preferredTimescale:600_000),start)==0,
              CMTimeCompare(CMTime(seconds:offset+seconds,preferredTimescale:600_000),end)==0
        else { throw Issue.invalidRange }
        let asset=AVURLAsset(url:bound.url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        try await withTaskCancellationHandler(operation:{
            try Task.checkCancellation()
            let actualDuration=try await asset.load(.duration)
            guard actualDuration.isNumeric,end<=actualDuration else { throw Issue.invalidRange }
            guard let track=try await asset.loadTracks(withMediaType:.audio).first else { throw Issue.noAudioEvidence }
            let available=try await track.load(.timeRange)
            let overlap=CMTimeRangeGetIntersection(CMTimeRange(start:start,end:end),otherRange:available)
            guard overlap.isValid,overlap.duration.isNumeric,overlap.duration > .zero else { throw Issue.noAudioEvidence }
            try Task.checkCancellation()
        },onCancel:{asset.cancelLoading()})
        // AudioEvidence measures real complete PCM bins on the first track;
        // empty/gapped source intervals are not synthesized as silence.
        let samples=try await AudioEvidence.beatSamples(url:bound.url,start:offset,duration:seconds,progress:progress)
        try Task.checkCancellation()
        guard !samples.isEmpty else { throw Issue.noAudioEvidence }
        return try AudioSyncScan(assetID:s.asset.id,sourceStartTicks:s.startTicks,durationTicks:s.durationTicks,observations:samples)
    }
}
