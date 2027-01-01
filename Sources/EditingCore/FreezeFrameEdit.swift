// SPDX-License-Identifier: MIT
import Foundation

public enum FreezeFrameError: LocalizedError, Equatable, Sendable {
    case unavailableClip, invalidPosition, transition, incompatibleBoundary, resolution, invalidStill
    public var errorDescription: String? {
        switch self {
        case .unavailableClip: return "Select a video to freeze the visible timeline frame."
        case .invalidPosition: return "Pause and scrub inside the selected video to freeze a frame."
        case .transition: return "Choose a frame outside picture transitions."
        case .incompatibleBoundary: return "A retimed clip crosses this frame at a fractional boundary. Move the playhead or adjust the speed."
        case .resolution: return "Freeze frame currently preserves canvases up to 1920 pixels per side. Choose a smaller canvas."
        case .invalidStill: return "The captured still cannot be inserted."
        }
    }
}

/// A frozen COMPOSITE, not a second video player or a held decoder. Prepare
/// the exact insertion before any media is created. All crossing lanes
/// split on the same timeline tick; every later lane moves by the hold.
/// No audio or caption samples are invented in the hold interval.
public struct FreezeFrameInsertion: Sendable {
    public static let durations: [Int64] = [300,600,1200,1800]
    public let tick: Int64
    public let duration: Int64
    private let shifted: Project

    public init(project: Project, selectedClipID: UUID, playhead: Int64, duration: Int64) throws {
        try project.validate()
        guard max(project.canvasWidth, project.canvasHeight) <= 1920 else { throw FreezeFrameError.resolution }
        guard let clip = project.clips.first(where: { $0.id == selectedClipID }),
              project.assets.first(where: { $0.id == clip.assetID })?.kind == .video,
              !clip.reversed else { throw FreezeFrameError.unavailableClip }
        guard Self.durations.contains(duration), playhead >= 0 else { throw FreezeFrameError.invalidPosition }
        let tick = playhead / CaptionBurnPlan.frameTicks * CaptionBurnPlan.frameTicks
        guard tick >= clip.timelineStartTicks, tick < clip.timelineStartTicks + clip.timelineDurationTicks else {
            throw FreezeFrameError.invalidPosition
        }
        let windows = try project.transitionWindows()
        guard !windows.contains(where: { $0.start <= tick && tick <= $0.end }) else {
            throw FreezeFrameError.transition
        }
        let crossing = project.clips.filter { $0.timelineStartTicks < tick &&
            tick < $0.timelineStartTicks + $0.timelineDurationTicks }
        var candidate = project
        do {
            for crossingClip in crossing {
                try candidate.split(clipID: crossingClip.id, atTimelineTick: tick)
            }
        } catch { throw FreezeFrameError.incompatibleBoundary }
        for i in candidate.clips.indices where candidate.clips[i].timelineStartTicks >= tick {
            let (start, overflow) = candidate.clips[i].timelineStartTicks.addingReportingOverflow(duration)
            guard !overflow else { throw TimelineError.rangeOverflow }
            candidate.clips[i].timelineStartTicks = start
        }
        // Preserve every transition outside the hold, exactly translated by
        // either zero or duration. Never silently prune a neighboring dip.
        let moved = try candidate.transitionWindows()
        guard moved.count == windows.count else { throw FreezeFrameError.transition }
        for (old,new) in zip(windows,moved) {
            let shift: Int64 = old.start > tick ? duration : 0
            let (start, so) = old.start.addingReportingOverflow(shift)
            let (cut, co) = old.cut.addingReportingOverflow(shift)
            let (end, eo) = old.end.addingReportingOverflow(shift)
            guard !so, !co, !eo, new.start == start, new.cut == cut, new.end == end, new.style == old.style else {
                throw FreezeFrameError.transition
            }
        }
        try candidate.validate()
        self.tick = tick
        self.duration = duration
        self.shifted = candidate
    }

    /// The app supplies an owned, clean rendered PNG. It already contains all
    /// visible layers and privacy effects, so no duplicate crop or effect is
    /// applied on this new still clip. It remains editable as ordinary media.
    public func completing(with still: MediaAsset, newID: UUID = UUID()) throws -> (project: Project, clipID: UUID) {
        guard still.kind == .image, still.durationTicks >= duration,
              !shifted.assets.contains(where: { $0.id == still.id }),
              !shifted.clips.contains(where: { $0.id == newID }) else { throw FreezeFrameError.invalidStill }
        var candidate = shifted
        candidate.assets.append(still)
        candidate.clips.append(Clip(id: newID, assetID: still.id, sourceDurationTicks: duration,
                                    timelineStartTicks: tick, track: 0))
        try candidate.validate()
        return (candidate,newID)
    }
}
