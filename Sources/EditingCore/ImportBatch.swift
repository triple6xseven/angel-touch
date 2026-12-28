import Foundation

/// A prepared batch is applied to the *current* project, never the project
/// snapshot from before asynchronous file-provider reads. Existing lanes and
/// edits survive; all imported assets are committed together or none are.
public enum ImportBatch {
    public static let maximumCount = 12

    public static func append(_ incoming: [MediaAsset], to current: Project)
        throws -> (project: Project, appended: [UUID]) {
        guard incoming.count <= maximumCount else { throw TimelineError.invalidAsset }
        try current.validate()
        var next = current
        var ends = [0: Int64(0), 1: Int64(0)]
        for clip in current.clips where ends[clip.track] != nil {
            let (end, overflow) = clip.timelineStartTicks.addingReportingOverflow(clip.timelineDurationTicks)
            guard !overflow else { throw TimelineError.rangeOverflow }
            ends[clip.track] = max(ends[clip.track] ?? 0, end)
        }
        var appended: [UUID] = []
        for asset in incoming {
            guard asset.durationTicks > 0 else { throw TimelineError.invalidAsset }
            let lane = asset.kind == .audio ? 1 : 0
            let start = ends[lane] ?? 0
            let (end, overflow) = start.addingReportingOverflow(asset.durationTicks)
            guard !overflow else { throw TimelineError.rangeOverflow }
            let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks,
                            timelineStartTicks: start, track: lane)
            next.assets.append(asset)
            next.clips.append(clip)
            appended.append(clip.id)
            ends[lane] = end
        }
        try next.validate()
        return (next, appended)
    }
}
