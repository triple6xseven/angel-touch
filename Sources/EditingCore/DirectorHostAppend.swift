// SPDX-License-Identifier: MIT
import Foundation

/// The baseline Director proposal is a standalone montage, not a replacement
/// for the open editor project. Append the reviewed clip values and IDs after
/// the end of *all* lanes, leaving the project and source references intact.
public enum DirectorHostAppend {
    /// Dry-run against the exact document, including inactive sequences. The
    /// host still checks its monotonic operation revision and native file keys.
    public static func appending(_ montage: Project, to current: ProjectDocument,
                                 reviewedBase: ProjectDocument) throws -> ProjectDocument {
        guard current == reviewedBase else { throw DirectorError.staleSource }
        try current.validate()
        let proposed = try appending(montage, to: current.activeProject)
        var next = current
        try next.commitActive(proposed, expectedSequenceID: reviewedBase.activeSequenceID)
        return next
    }

    public static func appending(_ montage: Project, to current: Project) throws -> Project {
        try current.validate()
        try montage.validate()
        guard !montage.clips.isEmpty, montage.transitions.isEmpty,
              montage.canvasWidth == current.canvasWidth, montage.canvasHeight == current.canvasHeight,
              montage.assets.allSatisfy({ current.assets.contains($0) }) else { throw DirectorError.staleSource }
        var end: Int64 = 0
        for clip in current.clips {
            guard let map = clip.timeMap else { throw DirectorError.staleSource }
            end = max(end, map.timelineEnd)
        }
        var result = current
        for clip in montage.clips {
            var placed = clip
            let (tick, overflow) = clip.timelineStartTicks.addingReportingOverflow(end)
            guard !overflow, !result.clips.contains(where: { $0.id == clip.id }) else { throw DirectorError.staleSource }
            placed.timelineStartTicks = tick
            result.clips.append(placed)
        }
        try result.validate()
        return result
    }
}
