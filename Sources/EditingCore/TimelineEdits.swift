import Foundation

public enum ClipDirection: Equatable, Sendable { case earlier, later }

public extension Project {
    /// Move to the adjacent chronological position on the selected lane.
    /// Keep the exact existing gap between the pair, total pair span,
    /// original source intervals and every other lane intact.
    @discardableResult
    mutating func moveClip(_ id: UUID, direction: ClipDirection) throws -> Bool {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == id }) else { throw TimelineError.missingClip }
        let lane = clips.indices.filter { clips[$0].track == clips[index].track }
            .sorted { clips[$0].timelineStartTicks < clips[$1].timelineStartTicks }
        guard let position = lane.firstIndex(of: index) else { throw TimelineError.missingClip }
        let adjacent = position + (direction == .earlier ? -1 : 1)
        guard lane.indices.contains(adjacent) else { return false }
        let first = lane[min(position, adjacent)], second = lane[max(position, adjacent)]
        let left = clips[first], right = clips[second]
        let gap = right.timelineStartTicks - (left.timelineStartTicks + left.timelineDurationTicks)
        var candidate = self
        candidate.clips[second].timelineStartTicks = left.timelineStartTicks
        candidate.clips[first].timelineStartTicks = try Self.shift(
            try Self.shift(left.timelineStartTicks, by: right.timelineDurationTicks), by: gap)
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
        return true
    }

    /// Remove one clip and close only the time it occupied. Deliberate
    /// neighboring gaps remain; all other picture/audio lanes stay fixed.
    mutating func rippleDelete(clipID: UUID) throws {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[index]
        let end = clip.timelineStartTicks + clip.timelineDurationTicks
        var candidate = self
        candidate.clips.remove(at: index)
        try candidate.shiftLane(clip.track, startingAt: end, by: -clip.timelineDurationTicks)
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
    }

    /// The original source interval may be restored or expanded, as long as
    /// it is within the original asset. Anchor the selected clip on the
    /// timeline and ripple later clips of that lane by the duration delta.
    mutating func rippleTrim(clipID: UUID, sourceStartTicks: Int64, sourceDurationTicks: Int64) throws {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[index]
        guard let asset = assets.first(where: { $0.id == clip.assetID }) else { throw TimelineError.missingAsset }
        guard sourceStartTicks >= 0, sourceDurationTicks > 0 else { throw TimelineError.invalidRange }
        let sourceEnd = try Self.shift(sourceStartTicks, by: sourceDurationTicks)
        guard sourceEnd <= asset.durationTicks else { throw TimelineError.trimOutsideClip }
        if sourceDurationTicks == clip.sourceDurationTicks && sourceStartTicks == clip.sourceStartTicks { return }
        let prevEnd = clip.timelineStartTicks + clip.timelineDurationTicks
        var candidate = self
        if let plan = clip.velocityPlan {
            // Extending beyond a curve's source extent is undefined. Reset the
            // curve explicitly before restoring external source material.
            guard sourceStartTicks >= clip.sourceStartTicks,
                  sourceEnd <= clip.sourceStartTicks + clip.sourceDurationTicks,
                  let slice = plan.slice(sourceOffsets: (sourceStartTicks - clip.sourceStartTicks)..<(sourceEnd - clip.sourceStartTicks))
            else { throw PlaybackSpeedError.unalignedBoundary }
            candidate.clips[index].velocityPlan = slice.isUnitSpeed ? nil : slice
        }
        candidate.clips[index].sourceStartTicks = sourceStartTicks
        candidate.clips[index].sourceDurationTicks = sourceDurationTicks
        let newDuration = candidate.clips[index].timelineDurationTicks
        guard newDuration > 0 else { throw PlaybackSpeedError.unalignedBoundary }
        try candidate.shiftLane(clip.track, startingAt: prevEnd, by: newDuration - clip.timelineDurationTicks)
        // Retain a motion curve on ordinary trims/splits. If the editor
        // explicitly restores source outside the old anchor, reuse the
        // preset across the new selection rather than silently dropping it.
        if let motion = clip.motion,
           sourceStartTicks < motion.sourceStartTicks || sourceEnd > motion.sourceEndTicks {
            candidate.clips[index].motion = ClipMotion(preset: motion.preset,
                sourceStartTicks: sourceStartTicks, sourceEndTicks: sourceEnd, curve: motion.curve)
        }
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
    }

    /// Retiming changes occupancy on only the selected lane. Keep original
    /// media, source-anchored effects, and other lanes fixed. A failed
    /// change is transactional; no hidden source trim to fit the rate.
    mutating func setPlaybackSpeed(clipID: UUID, speed: PlaybackSpeed?) throws {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[index]
        guard assets.first(where: { $0.id == clip.assetID })?.kind != .image, !clip.reversed
        else { throw PlaybackSpeedError.unsupportedClip }
        guard clip.playbackSpeed != speed || clip.velocityPlan != nil else { return }
        var candidate = self
        candidate.clips[index].playbackSpeed = speed
        candidate.clips[index].velocityPlan = nil
        let duration = candidate.clips[index].timelineDurationTicks
        guard duration > 0 else { throw PlaybackSpeedError.unalignedBoundary }
        let previousEnd = clip.timelineStartTicks + clip.timelineDurationTicks
        try candidate.shiftLane(clip.track, startingAt: previousEnd, by: duration - clip.timelineDurationTicks)
        candidate.pruneTransitions()
        try candidate.validate()
        self = candidate
    }

    /// One transaction for a whole velocity plan. Source anchors and all
    /// unrelated lanes survive; later clips on this lane move by the exact delta.
    mutating func setVelocityPlan(clipID: UUID, plan: VelocityPlan?) throws {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        let clip = clips[index]
        guard assets.first(where: { $0.id == clip.assetID })?.kind != .image, !clip.reversed
        else { throw PlaybackSpeedError.unsupportedClip }
        if let plan, plan.sourceDuration != clip.sourceDurationTicks { throw PlaybackSpeedError.unalignedBoundary }
        let normalized = plan.flatMap { $0.isUnitSpeed ? nil : $0 }
        guard clip.velocityPlan != normalized || clip.playbackSpeed != nil else { return }
        var next = self
        next.clips[index].velocityPlan = normalized
        next.clips[index].playbackSpeed = nil
        let duration = next.clips[index].timelineDurationTicks
        guard duration > 0 else { throw PlaybackSpeedError.unalignedBoundary }
        try next.shiftLane(clip.track, startingAt: clip.timelineStartTicks + clip.timelineDurationTicks,
                           by: duration - clip.timelineDurationTicks)
        next.pruneTransitions()
        try next.validate()
        self = next
    }

    /// A photo is a constant image, not a three-second recording. Its virtual
    /// clock may extend to one minute. Shared photo instances retain their
    /// own durations and positions; only the selected lane ripples.
    mutating func setPhotoDuration(clipID: UUID, durationTicks: Int64) throws {
        try validate()
        guard let clip = clips.first(where: { $0.id == clipID }),
              let assetIndex = assets.firstIndex(where: { $0.id == clip.assetID }) else {
            throw TimelineError.missingClip
        }
        guard assets[assetIndex].kind == .image, !clip.reversed,
              durationTicks >= 150, durationTicks <= 60 * Int64(Self.timescale) else {
            throw TimelineError.invalidRange
        }
        var candidate = self
        candidate.assets[assetIndex].durationTicks = max(assets[assetIndex].durationTicks, durationTicks)
        try candidate.rippleTrim(clipID: clipID, sourceStartTicks: 0, sourceDurationTicks: durationTicks)
        try candidate.validate()
        self = candidate
    }

    private static func shift(_ value: Int64, by delta: Int64) throws -> Int64 {
        let (shifted, overflow) = value.addingReportingOverflow(delta)
        guard !overflow, shifted >= 0 else { throw TimelineError.rangeOverflow }
        return shifted
    }

    private mutating func shiftLane(_ track: Int, startingAt boundary: Int64, by delta: Int64) throws {
        guard delta != 0 else { return }
        for index in clips.indices where clips[index].track == track && clips[index].timelineStartTicks >= boundary {
            clips[index].timelineStartTicks = try Self.shift(clips[index].timelineStartTicks, by: delta)
        }
    }
}
