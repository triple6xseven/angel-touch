// SPDX-License-Identifier: MIT
import Foundation

/// One explicit duration/alignment decision. The shorter alternative is
/// available only when the planner actually observed a duration tradeoff.
public enum DirectorRhythmReviewChoice: String, CaseIterable, Sendable {
    case prioritizeDuration, shorterAligned
}

/// The actual observed marks and cut locations in a bounded display raster.
/// Columns aggregate existing events; no interpolation or generated beat grid.
public struct DirectorRhythmReviewColumn: Equatable, Sendable {
    public let index: Int
    public let observedBeats: Int
    public let matchedCuts: Int
    public let unmatchedCuts: Int
}

public struct DirectorRhythmReview: Equatable, Sendable {
    public let revision: UUID
    public let base: Project
    public let choice: DirectorRhythmReviewChoice
    public let proposal: DirectorRhythmProposal
    public let montage: DirectorReviewedMontage?
    public let admissionIssue: DirectorRhythmMontageIssue?

    /// Construct the montage once. A change to choice, placement, or source
    /// requires a new review. The host can preview montage.project and apply
    /// the identical clip IDs; a review with overhang is display-only.
    public init(revision: UUID, base: Project, proposal: DirectorRhythmProposal,
                choice: DirectorRhythmReviewChoice, video: Clip, videoAsset: MediaAsset,
                soundtrack: Clip, soundtrackAsset: MediaAsset) throws {
        try base.validate()
        var placedSoundtrack = soundtrack
        placedSoundtrack.timelineStartTicks = proposal.soundtrack.proposedClip.timelineStartTicks
        // Check source identity even for a display-only overhang review.
        // Otherwise an old raw marker strip can describe a newly muted or
        // trimmed clip that the eventual montage would have refused.
        guard base.clips.contains(video), base.clips.contains(soundtrack),
              base.assets.contains(videoAsset), base.assets.contains(soundtrackAsset),
              DirectorScope(asset: videoAsset, clip: video) == proposal.baseline.scope,
              DirectorSoundtrackScope(asset: soundtrackAsset, clip: soundtrack) == proposal.soundtrack.sourceScope,
              placedSoundtrack == proposal.soundtrack.proposedClip,
              videoAsset.id != soundtrackAsset.id,
              base.clips.compactMap({ $0.timeMap?.timelineEnd }).max() == proposal.soundtrack.appendOriginTicks else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        let selected: DirectorRhythmProposal
        switch choice {
        case .prioritizeDuration: selected = proposal
        case .shorterAligned:
            guard let shorter = proposal.shorterBaselineAlternative() else {
                throw DirectorRhythmMontageIssue.invalidTiming
            }
            selected = shorter
        }
        // Scope identity deliberately excludes editable caption metadata.
        // Recheck today's stored cues against the displayed source windows
        // even if an old proposal was constructed outside the App session.
        // Trim boundaries are permitted; a cut strictly inside a current
        // clipped cue is not. Project.validate proved ordered, bounded cues.
        let boundaries = selected.shots.flatMap { [$0.range.start, $0.range.end] }.sorted()
        let scope = selected.baseline.scope.range
        var position = 0
        for cue in videoAsset.captionCues ?? [] {
            let lower = max(scope.start, cue.startTicks)
            let upper = min(scope.end, try cue.checkedEndTicks())
            guard lower < upper else { continue }
            while position < boundaries.count && boundaries[position] <= lower { position += 1 }
            if position < boundaries.count && boundaries[position] < upper {
                throw DirectorRhythmMontageIssue.staleSource
            }
        }
        self.revision = revision
        self.base = base
        self.choice = choice
        self.proposal = selected
        if selected.soundtrackOverhangTicks > 0 {
            self.montage = nil
            self.admissionIssue = .soundtrackOverhang
        } else if selected.shots.isEmpty ||
                    selected.durationTicks.addingReportingOverflow(selected.soundtrack.appendOriginTicks).overflow {
            self.montage = nil
            self.admissionIssue = .invalidTiming
        } else {
            self.montage = try selected.reviewedMontage(videoAsset: videoAsset, originalVideo: video,
                soundtrackAsset: soundtrackAsset, originalSoundtrack: soundtrack,
                canvasWidth: base.canvasWidth, canvasHeight: base.canvasHeight,
                matteAsset: video.subjectMatte.flatMap { matte in base.assets.first { $0.id == matte.assetID } })
            self.admissionIssue = nil
        }
    }

    /// The host additionally verifies the workspace epoch and both native
    /// source file keys. Exact project equality prevents an asynchronous
    /// review from silently rebasing on changed captions, tracks or edits.
    public func applying(to current: Project, revision: UUID) throws -> Project {
        guard self.revision == revision, current == base else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        guard let montage else {
            throw admissionIssue ?? DirectorRhythmMontageIssue.invalidTiming
        }
        return try montage.appending(to: current)
    }

    /// A refined shot retains its original Director identity. Existing
    /// pin/replace/exclude commands operate on this original range, not on
    /// the proposed rhythm-adjusted range which might not be an alternative.
    public func originalRange(forDisplayedRange range: DirectorRange) -> DirectorRange? {
        proposal.shots.first { $0.range == range }?.original.range
    }

    public func columns(maximum: Int = 240) -> [DirectorRhythmReviewColumn] {
        let count = min(maximum, 320)
        guard count > 0, proposal.durationTicks > 0 else { return [] }
        let duration = proposal.durationTicks
        var beats = [Int](repeating: 0, count: count)
        var matched = beats
        var unmatched = beats
        func column(_ tick: Int64) -> Int? {
            guard tick >= 0, tick < duration else { return nil }
            return Int(tick * Int64(count) / duration)
        }
        for marker in proposal.soundtrack.beats {
            if let i = column(marker.draftTick) { beats[i] += 1 }
        }
        for cut in proposal.cuts {
            if let i = column(cut.draftTick) {
                if cut.marker != nil { matched[i] += 1 } else { unmatched[i] += 1 }
            }
        }
        return (0..<count).map { .init(index: $0, observedBeats: beats[$0],
                                      matchedCuts: matched[$0], unmatchedCuts: unmatched[$0]) }
    }
}
