import Foundation

/// A slideshow pass only fills empty motion slots on a single lane. Existing
/// clip curves remain attached to their sources, including after compaction.
public enum SlideshowMotion: Sendable, CaseIterable {
    case zoom, drift

    fileprivate func preset(for index: Int) -> MotionPreset {
        switch self {
        case .zoom: index.isMultiple(of: 2) ? .pushIn : .pullOut
        case .drift: index.isMultiple(of: 2) ? .driftLeft : .driftRight
        }
    }
}

public extension Project {
    private func sortedIndices(on track: Int) -> [Int] {
        clips.indices.filter { clips[$0].track == track }
            .sorted { clips[$0].timelineStartTicks < clips[$1].timelineStartTicks }
    }

    private func stillsForMotion(on track: Int) -> [Int] {
        let photos = Set(assets.lazy.filter { $0.kind == .image }.map(\.id))
        return sortedIndices(on: track).filter { index in
            let clip = clips[index]
            return photos.contains(clip.assetID) && !clip.reversed && clip.motion == nil &&
                clip.visualLayout?.webcam == nil
        }
    }

    func unanimatedPhotoCount(on track: Int) -> Int { stillsForMotion(on: track).count }

    /// Build and validate one candidate so large batches do not trigger one
    /// composition rebuild, history snapshot and autosave for each photo.
    @discardableResult
    mutating func animatePhotos(on track: Int, pattern: SlideshowMotion) throws -> UUID? {
        try validate()
        var candidate = self
        let indices = stillsForMotion(on: track)
        for (order, index) in indices.enumerated() {
            let clip = clips[index]
            candidate.clips[index].motion = ClipMotion(preset: pattern.preset(for: order),
                                                       sourceStartTicks: clip.sourceStartTicks,
                                                       sourceEndTicks: clip.sourceStartTicks + clip.sourceDurationTicks)
        }
        try candidate.validate()
        self = candidate
        return indices.first.map { clips[$0].id }
    }

    /// Includes leading and internal gaps. Never treat another track's tail
    /// as a gap to fill, or a gap on another track as permission to move it.
    func containsGaps(on track: Int) -> Bool {
        var next: Int64 = 0
        for i in sortedIndices(on: track) {
            guard clips[i].timelineStartTicks == next else { return true }
            let (end, overflow) = next.addingReportingOverflow(clips[i].timelineDurationTicks)
            guard !overflow else { return false }
            next = end
        }
        return false
    }

    mutating func closeGaps(on track: Int) throws {
        try validate()
        var candidate = self
        var position: Int64 = 0
        for i in sortedIndices(on: track) {
            // Ordered non-overlapping intervals can only move earlier.
            // Their running sum is bounded by the validated last end.
            candidate.clips[i].timelineStartTicks = position
            position += clips[i].timelineDurationTicks
        }
        try candidate.validate()
        self = candidate
    }
}
