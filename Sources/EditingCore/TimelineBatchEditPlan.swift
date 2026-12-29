// SPDX-License-Identifier: MIT
import Foundation

/// Prepare a complete change against one validated snapshot. Keep the two
/// selection bookmarks with the corresponding history entry in the host.
/// No selection or marker metadata enters the project file.
public struct TimelineBatchEditPlan: Sendable {
    public enum Action: Equatable, Sendable {
        case move(by: Int64)
        case duplicate
        case delete
        case rippleDelete
        case closeGaps
    }

    public enum Failure: Error, Equatable, Sendable {
        case staleProject, invalidSelection, unchanged
    }

    public let projectBefore: Project
    public let projectAfter: Project
    public let before: TimelineSelection
    public let after: TimelineSelection

    public init(project: Project, selection: TimelineSelection, action: Action) throws {
        try project.validate()
        let ids = selection.ids
        let group = project.clips.filter { ids.contains($0.id) }
        guard !group.isEmpty, group.count == ids.count,
              let primary = group.first(where: { $0.id == selection.primaryID }),
              (0...Self.duration(project)).contains(selection.playheadTick)
        else { throw Failure.invalidSelection }

        var candidate = project
        var nextIDs = ids
        var focus: UUID? = primary.id
        var tick = selection.playheadTick
        let tracks = Set(group.map(\.track))
        switch action {
        case .move(let delta):
            // Move as a unit. Individual moves could temporarily collide
            // with another member or invalidate an internal transition.
            for i in candidate.clips.indices where ids.contains(candidate.clips[i].id) {
                candidate.clips[i].timelineStartTicks = try Self.shift(project.clips[i].timelineStartTicks, by: delta)
            }
        case .duplicate:
            // Align the earliest copy to the latest participating lane end.
            // Every copy receives the same offset, including on other tracks.
            let laneEnd = project.clips.reduce(Int64(0)) { end, clip in
                tracks.contains(clip.track) ? max(end, clip.timelineStartTicks + clip.timelineDurationTicks) : end
            }
            let delta = laneEnd - (group.map(\.timelineStartTicks).min() ?? 0)
            var copies: [UUID: UUID] = [:]
            for clip in group {
                var copy = clip
                copy.id = UUID()
                copies[clip.id] = copy.id
                copy.timelineStartTicks = try Self.shift(clip.timelineStartTicks, by: delta)
                candidate.clips.append(copy)
            }
            for var transition in project.transitions {
                guard let left = copies[transition.fromClipID], let right = copies[transition.toClipID] else { continue }
                transition.fromClipID = left
                transition.toClipID = right
                candidate.transitions.append(transition)
            }
            nextIDs = Set(copies.values)
            focus = copies[primary.id]
        case .delete, .rippleDelete:
            if group.count == 1 {
                if action == .delete {
                    try candidate.delete(clipID: primary.id)
                } else {
                    try candidate.rippleDelete(clipID: primary.id)
                }
            } else {
                if action == .rippleDelete {
                    // Sum only occupied time on each individual lane, keeping
                    // deliberate gaps. Valid nonoverlapping spans bound the sum.
                    var removed: [Int: Int64] = [:]
                    let order = project.clips.indices.sorted {
                        project.clips[$0].timelineStartTicks < project.clips[$1].timelineStartTicks
                    }
                    for i in order {
                        let clip = project.clips[i]
                        if ids.contains(clip.id) {
                            removed[clip.track, default: 0] += clip.timelineDurationTicks
                        } else {
                            candidate.clips[i].timelineStartTicks -= removed[clip.track] ?? 0
                        }
                    }
                }
                candidate.clips.removeAll { ids.contains($0.id) }
                candidate.transitions.removeAll { ids.contains($0.fromClipID) || ids.contains($0.toClipID) }
            }
            let nearest = candidate.clips.min { left, right in
                func rank(_ clip: Clip) -> (Int, Int64, Int64) {
                    (clip.track == primary.track ? 0 : 1, abs(clip.timelineStartTicks - tick), clip.timelineStartTicks)
                }
                return rank(left) < rank(right)
            }
            focus = nearest?.id
            nextIDs = Set([focus].compactMap { $0 })
        case .closeGaps:
            // Group once, then compact the selected lanes in the same candidate.
            // A per-lane Project edit would validate and copy every clip again.
            var lanes: [Int: [Int]] = [:]
            for i in project.clips.indices where tracks.contains(project.clips[i].track) {
                lanes[project.clips[i].track, default: []].append(i)
            }
            for indices in lanes.values {
                let ordered = indices.sorted { project.clips[$0].timelineStartTicks < project.clips[$1].timelineStartTicks }
                var position: Int64 = 0
                for i in ordered {
                    candidate.clips[i].timelineStartTicks = position
                    position = try Self.shift(position, by: project.clips[i].timelineDurationTicks)
                }
            }
        }

        // A stranded dip, overflow or collision rejects the entire plan.
        try candidate.validate()
        guard candidate != project else { throw Failure.unchanged }
        if action != .delete && action != .rippleDelete,
           let next = candidate.clips.first(where: { $0.id == focus }) {
            // Carry the local playhead offset inside the primary clip.
            // Otherwise bring a new duplicate into view, or retain project time.
            let offset = tick - primary.timelineStartTicks
            if (0..<primary.timelineDurationTicks).contains(offset) {
                tick = next.timelineStartTicks + offset
            } else if action == .duplicate {
                tick = next.timelineStartTicks
            }
        }
        self.projectBefore = project
        self.projectAfter = candidate
        self.before = selection
        self.after = TimelineSelection(ids: nextIDs, primaryID: focus, playheadTick: min(tick, Self.duration(candidate)))
    }

    private static func shift(_ tick: Int64, by delta: Int64) throws -> Int64 {
        let (next, overflow) = tick.addingReportingOverflow(delta)
        guard !overflow else { throw TimelineError.rangeOverflow }
        guard next >= 0 else { throw TimelineError.invalidRange }
        return next
    }

    private static func duration(_ validated: Project) -> Int64 {
        validated.clips.reduce(0) { max($0, $1.timelineStartTicks + $1.timelineDurationTicks) }
    }

    /// The host can stage updates on a copy of its ProjectHistory while
    /// preparing media, and install that copy only after preparation succeeds.
    public func apply(to history: inout ProjectHistory) throws -> TimelineSelection {
        guard history.current == projectBefore else { throw Failure.staleProject }
        try history.edit { $0 = projectAfter }
        return after
    }

    public func undo(in history: inout ProjectHistory) throws -> TimelineSelection {
        guard history.current == projectAfter else { throw Failure.staleProject }
        var staged = history
        staged.undo()
        guard staged.current == projectBefore else { throw Failure.staleProject }
        history = staged
        return before
    }

    public func redo(in history: inout ProjectHistory) throws -> TimelineSelection {
        guard history.current == projectBefore else { throw Failure.staleProject }
        var staged = history
        staged.redo()
        guard staged.current == projectAfter else { throw Failure.staleProject }
        history = staged
        return after
    }
}
