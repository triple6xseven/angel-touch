// SPDX-License-Identifier: MIT
import Foundation

/// Slip replaces the source interval behind a fixed timeline interval.
/// Unlike Trim, neither cut, track, output duration nor relative rate plan moves.
public enum SourceSlipError: Error, Equatable, Sendable, LocalizedError {
    case unsupportedClip, sourceReviewRequired, outsideHandles, staleTarget

    public var errorDescription: String? {
        switch self {
        case .unsupportedClip: return "Slip is available for forward video and audio clips."
        case .sourceReviewRequired: return "Review privacy masks and clean-frame repair before changing this source interval."
        case .outsideHandles: return "No source handle is available at this position without changing the existing source-anchored edits."
        case .staleTarget: return "The selected clip or source changed. Review the slip again."
        }
    }
}

/// Reviewable source-only edit. The caller can preview both source ranges
/// and commit once via ProjectHistory. No media access or project format change.
public struct SourceSlipEdit: Equatable, Sendable {
    public let original: Clip
    public let replacement: Clip
    public let availableStarts: ClosedRange<Int64>
    private let assetFilename: String
    private let assetDuration: Int64
    private let assetKind: MediaAsset.Kind
    private let matteAsset: MediaAsset?

    /// Existing time-dependent edits retain their absolute source anchors.
    /// A slip cannot silently restart a fade, retime a camera path, or reveal
    /// another interval of a masked/repaired clip. Such content requires a
    /// separate explicit review rather than automatic transfer.
    public static func prepare(in project: Project, clipID: UUID, sourceStartTicks: Int64) throws -> Self {
        try project.validate()
        guard let clip = project.clips.first(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        guard let asset = project.assets.first(where: { $0.id == clip.assetID }) else { throw TimelineError.missingAsset }
        guard (asset.kind == .video || asset.kind == .audio), !clip.reversed else { throw SourceSlipError.unsupportedClip }
        guard clip.privacyMask == nil, clip.cleanPlate == nil else { throw SourceSlipError.sourceReviewRequired }
        let duration = clip.sourceDurationTicks
        var first: Int64 = 0, last = asset.durationTicks - duration
        if let motion = clip.motion {
            first = max(first, motion.sourceStartTicks)
            last = min(last, motion.sourceEndTicks - duration)
        }
        if let audio = clip.audioEnvelope {
            first = max(first, audio.sourceStartTicks)
            last = min(last, audio.sourceEndTicks - duration)
        }
        // A foreground matte has an immutable source-time coverage, not
        // a mask that may be stretched across the newly exposed handles.
        var matteAsset: MediaAsset? = nil
        if let matte = clip.subjectMatte {
            first = max(first, matte.sourceStartTicks)
            last = min(last, matte.sourceStartTicks + matte.sourceDurationTicks - duration)
            matteAsset = project.assets.first(where: { $0.id == matte.assetID })
        }
        // A validated current clip is inside every retained anchor interval.
        guard first <= last, sourceStartTicks >= first, sourceStartTicks <= last else { throw SourceSlipError.outsideHandles }
        var replacement = clip
        replacement.sourceStartTicks = sourceStartTicks
        var candidate = project
        guard let index = candidate.clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        candidate.clips[index] = replacement
        try candidate.validate()
        return Self(original: clip, replacement: replacement, availableStarts: first...last,
                    assetFilename: asset.filename, assetDuration: asset.durationTicks, assetKind: asset.kind,
                    matteAsset: matteAsset)
    }

    /// Recheck the reviewed clip against the live graph. Unrelated edits and
    /// current asset captions are retained, never overwritten by a stale copy.
    /// A native host must separately revalidate physical source and matte identity, plus
    /// any active project/revision before an asynchronous preview/apply.
    public func applying(to project: Project) throws -> Project {
        try project.validate()
        guard let index = project.clips.firstIndex(where: { $0.id == original.id }),
              project.clips[index] == original,
              let asset = project.assets.first(where: { $0.id == original.assetID }),
              asset.filename == assetFilename, asset.durationTicks == assetDuration, asset.kind == assetKind
        else { throw SourceSlipError.staleTarget }
        if let matteAsset, !project.assets.contains(matteAsset) {
            throw SourceSlipError.staleTarget
        }
        var candidate = project
        candidate.clips[index] = replacement
        try candidate.validate()
        return candidate
    }
}
