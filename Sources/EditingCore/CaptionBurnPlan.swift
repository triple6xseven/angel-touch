// SPDX-License-Identifier: MIT
import Foundation

/// A render-only export choice. Styles change appearance, never caption text
/// or timing, and are not written into the editable project.
public enum CaptionBurnStyle: String, CaseIterable, Equatable, Hashable, Sendable {
    case classic, bold, minimal
}

/// One combined plain-text layer. Starts lie on the 30fps output-frame grid;
/// ends lie on that grid or the (possibly partial-frame) exact project end.
public struct CaptionBurnInterval: Equatable, Sendable {
    public let startTicks: Int64
    public let endTicks: Int64
    public let text: String
}

public enum CaptionBurnPlanError: Error, Equatable, Sendable, LocalizedError {
    case durationLimit, complexityLimit, invalidRange, unrepresentableInterval, canvasLimit

    public var errorDescription: String? {
        switch self {
        case .canvasLimit:
            return "Burn-in supports up to 4K. Export clean MP4 and SRT at the original size, or explicitly choose a smaller canvas."
        case .durationLimit:
            return "Burn-in supports projects up to 60 minutes. Shorten this montage or use SRT export."
        case .complexityLimit:
            return "Burn-in caption limits were exceeded. Use at most 4,096 projected cues, 256 combined intervals, 2,048 UTF-8 bytes per interval and 128 KiB of combined text, or export SRT."
        case .invalidRange:
            return "A caption interval cannot be represented on this project timeline."
        case .unrepresentableInterval:
            return "A caption change falls between 30fps output frames. Extend or adjust its timing, or export SRT instead."
        }
    }
}

/// A bounded, validated burn-in recipe for exact 600Hz project coordinates and
/// a 30fps movie. The render adapter consumes this plan without changing the
/// source assets or live preview. Construction does not open or render media.
public struct CaptionBurnPlan: Equatable, Sendable {
    public static let frameTicks = Int64(Project.timescale) / 30 // 20 ticks at 600Hz
    public static let maximumDurationTicks = Int64(Project.timescale) * 3_600
    public static let maximumProjectedCues = 4_096
    public static let maximumIntervals = 256
    public static let maximumTextUTF8Bytes = 2_048
    public static let maximumTotalTextUTF8Bytes = 128 * 1_024

    public let intervals: [CaptionBurnInterval]
    public let durationTicks: Int64
    public let style: CaptionBurnStyle
    public let dynamic: DynamicCaptionTimeline?

    /// A frame at tick f displays the combined text active at f in the
    /// canonical timeline. Ceiling both shared boundaries is exactly the
    /// first output frame at/after the corresponding boundary. Reject any
    /// distinct combined interval with no sampled frame, instead of hiding it.
    /// The final end is clamped to the exact movie duration, not extended.
    public static func make(project: Project, style: CaptionBurnStyle) throws -> CaptionBurnPlan? {
        let projected: [TimelineCaption]
        do {
            projected = try CaptionTimeline.projected(project: project, limit: maximumProjectedCues)
        } catch CaptionTimelineError.tooManyCaptions {
            throw CaptionBurnPlanError.complexityLimit
        }
        let hasDynamic = project.hasProjectedDynamicCaptions
        guard !projected.isEmpty else {
            if hasDynamic { throw CaptionBurnPlanError.unrepresentableInterval }
            return nil
        }
        guard let resolution = CanvasResolution(width: project.canvasWidth, height: project.canvasHeight),
              !resolution.exceedsUHD else { throw CaptionBurnPlanError.canvasLimit }

        // Match MediaPipeline's complete timeline, including picture/audio
        // gaps and a later uncaptioned clip.
        var duration: Int64 = 0
        for clip in project.clips {
            let (end, overflow) = clip.timelineStartTicks.addingReportingOverflow(clip.timelineDurationTicks)
            guard !overflow else { throw CaptionBurnPlanError.invalidRange }
            duration = max(duration, end)
        }
        guard duration > 0 else { throw CaptionBurnPlanError.invalidRange }
        guard duration <= maximumDurationTicks else { throw CaptionBurnPlanError.durationLimit }

        let combined: [(start: Int64, end: Int64, text: String)]
        do {
            combined = try CaptionTimeline.combinedPlainIntervals(from: projected,
                limit: maximumIntervals, perTextLimit: maximumTextUTF8Bytes,
                totalTextLimit: maximumTotalTextUTF8Bytes)
        } catch CaptionTimelineError.tooManyCaptions {
            throw CaptionBurnPlanError.complexityLimit
        }

        var intervals: [CaptionBurnInterval] = []
        intervals.reserveCapacity(combined.count)
        var previousEnd: Int64 = 0
        for interval in combined {
            guard interval.start >= 0, interval.end > interval.start, interval.end <= duration
            else { throw CaptionBurnPlanError.invalidRange }
            let start = try nextFrameTick(atOrAfter: interval.start)
            let end = min(duration, try nextFrameTick(atOrAfter: interval.end))
            guard start < end else { throw CaptionBurnPlanError.unrepresentableInterval }
            guard start >= previousEnd else { throw CaptionBurnPlanError.invalidRange }
            intervals.append(CaptionBurnInterval(startTicks: start, endTicks: end, text: interval.text))
            previousEnd = end
        }
        // Every combined caption either has its own output interval or the
        // function has thrown. Nil remains reserved for no projected captions.
        guard !intervals.isEmpty else { throw CaptionBurnPlanError.invalidRange }
        let dynamic: DynamicCaptionTimeline?
        if hasDynamic {
            let prepared = try DynamicCaptionTimeline.prepare(project: project, legacyStyle: style)
            guard prepared.durationTicks == duration, !prepared.pages.isEmpty else { throw CaptionBurnPlanError.invalidRange }
            // Every group must actually reach the native 30fps output clock.
            // The transcript retains the exact unsampled interval for a
            // manual adjustment; do not extend it to fabricate an accent.
            guard prepared.collapsedGroups.isEmpty, prepared.unsampledGroups.isEmpty else {
                throw CaptionBurnPlanError.unrepresentableInterval
            }
            dynamic = prepared
        } else { dynamic = nil }
        return CaptionBurnPlan(intervals: intervals, durationTicks: duration, style: style, dynamic: dynamic)
    }

    private static func nextFrameTick(atOrAfter tick: Int64) throws -> Int64 {
        guard tick >= 0, frameTicks > 0 else { throw CaptionBurnPlanError.invalidRange }
        let remainder = tick % frameTicks
        if remainder == 0 { return tick }
        let (next, overflow) = tick.addingReportingOverflow(frameTicks - remainder)
        guard !overflow else { throw CaptionBurnPlanError.invalidRange }
        return next
    }
}
