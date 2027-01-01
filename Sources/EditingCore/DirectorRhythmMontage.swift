// SPDX-License-Identifier: MIT
import Foundation

public enum DirectorRhythmMontageIssue: LocalizedError, Equatable {
    case staleSource, soundtrackOverhang, invalidTiming, staleAppendOrigin, missingSubjectMatte
    public var errorDescription: String? {
        switch self {
        case .staleSource: return "The reviewed video or soundtrack changed."
        case .soundtrackOverhang: return "Choose a shorter soundtrack trim or placement to keep the draft duration."
        case .missingSubjectMatte: return "The reviewed subject matte must accompany the source clip."
        case .invalidTiming: return "The reviewed montage could not be represented on the timeline."
        case .staleAppendOrigin: return "The project duration changed. Review the updated placement before applying."
        }
    }
}

/// Proposal for future transition/velocity review, not an automatic retiming
/// request. Boundary source coordinates come from each actual ClipTimeMap.
public struct DirectorTimingBoundary: Equatable, Sendable {
    public let outgoingClipID: UUID
    public let incomingClipID: UUID
    public let outgoingSourceBoundary: Int64
    public let incomingSourceBoundary: Int64
    public let draftTick: Int64
    public let projectTick: Int64
    public let observedSoundtrackMarker: DirectorProjectedBeat?
}

/// Construct once per reviewed proposal. Preview/export and Apply refer to the
/// same immutable timeline, clip IDs and exact reviewed append origin. A host
/// additionally validates both native file keys and the workspace revision.
public struct DirectorReviewedMontage: Equatable, Sendable {
    public let project: Project
    public let originalVideo: Clip
    public let originalSoundtrack: Clip
    public let videoAsset: MediaAsset
    public let soundtrackAsset: MediaAsset
    public let appendOriginTicks: Int64
    public let boundaries: [DirectorTimingBoundary]

    public func appending(to current: Project) throws -> Project {
        try current.validate()
        guard current.canvasWidth == project.canvasWidth, current.canvasHeight == project.canvasHeight,
              project.assets.allSatisfy({ current.assets.contains($0) }),
              current.assets.contains(videoAsset), current.assets.contains(soundtrackAsset),
              current.clips.contains(originalVideo), current.clips.contains(originalSoundtrack) else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        var end: Int64 = 0
        for clip in current.clips {
            guard let map = clip.timeMap else { throw DirectorRhythmMontageIssue.invalidTiming }
            end = max(end, map.timelineEnd)
        }
        guard end == appendOriginTicks else { throw DirectorRhythmMontageIssue.staleAppendOrigin }
        var result = current
        for clip in project.clips {
            var placed = clip
            let (tick, overflow) = clip.timelineStartTicks.addingReportingOverflow(appendOriginTicks)
            guard !overflow, !result.clips.contains(where: { $0.id == placed.id }) else {
                throw DirectorRhythmMontageIssue.invalidTiming
            }
            placed.timelineStartTicks = tick
            result.clips.append(placed)
        }
        // No transitions requested in this first timing contract. Preserve all
        // current project data and apply the reviewed draft in one value change.
        try result.validate()
        return result
    }
}

public extension DirectorRhythmProposal {
    /// A separate soundtrack reference can be shorter than the montage (an
    /// explicitly disclosed silent tail from the bed), but cannot silently
    /// create a longer video, loop, stretch, or truncate the chosen audio.
    func reviewedMontage(videoAsset: MediaAsset, originalVideo: Clip,
                         soundtrackAsset: MediaAsset, originalSoundtrack: Clip,
                         canvasWidth: Int, canvasHeight: Int, matteAsset: MediaAsset? = nil) throws -> DirectorReviewedMontage {
        var selected = originalSoundtrack
        selected.timelineStartTicks = soundtrack.proposedClip.timelineStartTicks
        guard !shots.isEmpty, DirectorScope(asset: videoAsset, clip: originalVideo) == baseline.scope,
              DirectorSoundtrackScope(asset: soundtrackAsset, clip: originalSoundtrack) == soundtrack.sourceScope,
              selected == soundtrack.proposedClip,
              videoAsset.id != soundtrackAsset.id else { throw DirectorRhythmMontageIssue.staleSource }
        guard soundtrackOverhangTicks == 0 else { throw DirectorRhythmMontageIssue.soundtrackOverhang }
        guard !durationTicks.addingReportingOverflow(soundtrack.appendOriginTicks).overflow else {
            throw DirectorRhythmMontageIssue.invalidTiming
        }
        guard try DirectorMontageAssets.preservesCaptionBoundaries(ranges: shots.map(\.range),
            scope: baseline.scope.range, cues: videoAsset.captionCues) else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        let companions: [MediaAsset]
        do { companions = try DirectorMontageAssets.matteCompanion(video: videoAsset, original: originalVideo, supplied: matteAsset) }
        catch { throw DirectorRhythmMontageIssue.missingSubjectMatte }
        var pictures: [Clip] = []
        pictures.reserveCapacity(shots.count)
        for shot in shots {
            var clip = originalVideo
            clip.id = UUID()
            clip.sourceStartTicks = shot.range.start
            clip.sourceDurationTicks = shot.range.duration
            clip.timelineStartTicks = shot.draftStartTicks
            guard let map = clip.timeMap, map.isUnitSpeed,
                  map.sourceStart == shot.range.start, map.sourceEnd == shot.range.end,
                  map.timelineStart == shot.draftStartTicks, map.timelineEnd == shot.draftEndTicks else {
                throw DirectorRhythmMontageIssue.invalidTiming
            }
            pictures.append(clip)
        }
        var bed = soundtrack.proposedClip
        bed.id = UUID()
        bed.track = 1 // separate lane in this standalone draft; retain source trim and gain
        guard let bedMap = bed.timeMap, bedMap.timelineStart == soundtrack.draftStartTicks,
              bedMap.timelineEnd == soundtrack.draftEndTicks else { throw DirectorRhythmMontageIssue.invalidTiming }
        let output = Project(assets: [videoAsset, soundtrackAsset] + companions, clips: pictures + [bed],
                             canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        try output.validate()
        guard cuts.count == pictures.count - 1 else { throw DirectorRhythmMontageIssue.invalidTiming }
        var boundaries: [DirectorTimingBoundary] = []
        for i in cuts.indices {
            let outgoing = pictures[i], incoming = pictures[i+1], cut = cuts[i]
            guard let left = outgoing.timeMap, let right = incoming.timeMap,
                  cut.draftTick == left.timelineEnd, cut.draftTick == right.timelineStart,
                  let a = left.sourceBoundary(atTimelineTick: cut.draftTick),
                  let b = right.sourceBoundary(atTimelineTick: cut.draftTick) else {
                throw DirectorRhythmMontageIssue.invalidTiming
            }
            let (tick, overflow) = cut.draftTick.addingReportingOverflow(soundtrack.appendOriginTicks)
            guard !overflow else { throw DirectorRhythmMontageIssue.invalidTiming }
            boundaries.append(.init(outgoingClipID: outgoing.id, incomingClipID: incoming.id,
                outgoingSourceBoundary: a, incomingSourceBoundary: b, draftTick: cut.draftTick,
                projectTick: tick, observedSoundtrackMarker: cut.marker))
        }
        return DirectorReviewedMontage(project: output, originalVideo: originalVideo,
            originalSoundtrack: originalSoundtrack, videoAsset: videoAsset, soundtrackAsset: soundtrackAsset,
            appendOriginTicks: soundtrack.appendOriginTicks, boundaries: boundaries)
    }
}
