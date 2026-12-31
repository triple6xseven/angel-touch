// SPDX-License-Identifier: MIT
import Foundation

/// A temporary mix for a single forward clip. Only the explicit Apply action
/// passes draft values to Project.setAudioEnvelope. No project data is mutated here.
public struct WaveformFadePlan: Equatable, Sendable {
    public enum Side: String, Sendable { case fadeIn, fadeOut }

    public struct Point: Equatable, Sendable {
        public let fraction: Double
        public let gain: Double
    }

    public let map: ClipTimeMap
    public private(set) var draft: ClipAudioEnvelope
    private let saved: ClipAudioEnvelope?
    private let rateBoundaries: [Int64]

    public init?(clip: Clip) {
        guard let map = clip.timeMap, !map.reversed else { return nil }
        self.map = map
        saved = clip.audioEnvelope

        // Intersect the two inherited ramps with the selected source. The draft
        // may start at zero even when the saved curve starts halfway up a ramp.
        var fadeIn: Int64 = 0, fadeOut: Int64 = 0
        if let old = clip.audioEnvelope {
            guard old.sourceStartTicks <= map.sourceStart, old.sourceEndTicks >= map.sourceEnd else { return nil }
            fadeIn = max(0, min(map.sourceEnd, old.sourceStartTicks + old.fadeInTicks)
                         - max(map.sourceStart, old.sourceStartTicks))
            fadeOut = max(0, min(map.sourceEnd, old.sourceEndTicks)
                          - max(map.sourceStart, old.sourceEndTicks - old.fadeOutTicks))
        }
        guard let draft = ClipAudioEnvelope(sourceStartTicks: map.sourceStart,
                                             sourceDurationTicks: map.sourceDuration,
                                             gainPercent: clip.audioEnvelope?.gainPercent ?? 100,
                                             fadeInTicks: fadeIn, fadeOutTicks: fadeOut) else { return nil }
        self.draft = draft
        var positions = [map.sourceStart]
        if let pieces = clip.velocityPlan?.pieces {
            var position = map.sourceStart
            for piece in pieces.dropLast() {
                position += piece.sourceTicks
                positions.append(position)
            }
        }
        rateBoundaries = positions + [map.sourceEnd]
    }

    public var inherited: Bool {
        guard let saved else { return false }
        return saved.sourceStartTicks != map.sourceStart || saved.sourceEndTicks != map.sourceEnd
    }

    public var hasChanges: Bool {
        if let saved { return draft != saved }
        return draft.gainPercent != 100 || draft.fadeInTicks > 0 || draft.fadeOutTicks > 0
    }

    /// Gain is a linear amplitude ratio, independent of the source PCM level.
    public var gainDecibels: Double {
        draft.gainPercent == 0 ? -.infinity : 20 * log10(Double(draft.gainPercent) / 100)
    }

    public var savedCurve: [Point] { curve(saved) }
    public var draftCurve: [Point] { curve(draft) }

    private func curve(_ envelope: ClipAudioEnvelope?) -> [Point] {
        let ticks = Set(rateBoundaries + (envelope?.breakpointTicks ?? []))
        return ticks.sorted().compactMap { tick in
            guard let boundary = map.timelineBoundary(atSourceTick: tick) else { return nil }
            return Point(fraction: Double(boundary - map.timelineStart) / Double(map.timelineDuration),
                         gain: envelope?.gain(atExactSourceTick: tick) ?? 1)
        }
    }

    public func length(_ side: Side) -> Int64 {
        side == .fadeIn ? draft.fadeInTicks : draft.fadeOutTicks
    }

    public func maximum(_ side: Side) -> Int64 {
        map.sourceDuration - length(side == .fadeIn ? .fadeOut : .fadeIn)
    }

    /// Both handles move on the playback clock. The stored fade durations
    /// remain on the source clock, including fractions of a timeline tick.
    private func offset(_ side: Side) -> Int64 {
        let source = side == .fadeIn ? map.sourceStart + draft.fadeInTicks : map.sourceEnd - draft.fadeOutTicks
        return (map.timelineBoundary(atSourceTick: source) ?? map.timelineStart) - map.timelineStart
    }

    public func timelineTicks(_ side: Side) -> Int64 {
        side == .fadeIn ? offset(side) : map.timelineDuration - offset(side)
    }

    public func fraction(_ side: Side) -> Double {
        Double(offset(side)) / Double(map.timelineDuration)
    }

    public mutating func setGain(_ percent: Int) {
        replace(gain: min(100, max(0, percent)), fadeIn: draft.fadeInTicks, fadeOut: draft.fadeOutTicks)
    }

    public mutating func setLength(_ ticks: Int64, for side: Side) {
        let bounded = max(0, min(maximum(side), ticks))
        replace(gain: draft.gainPercent, fadeIn: side == .fadeIn ? bounded : draft.fadeInTicks,
                fadeOut: side == .fadeOut ? bounded : draft.fadeOutTicks)
    }

    public mutating func adjust(_ side: Side, by ticks: Int64) {
        let current = length(side)
        setLength(current + min(maximum(side) - current, max(-current, ticks)), for: side)
    }

    public mutating func drag(_ side: Side, to timelineFraction: Double) {
        guard timelineFraction.isFinite else { return }
        let scaled = (min(1, max(0, timelineFraction)) * Double(map.timelineDuration)).rounded()
        let elapsed = min(map.timelineDuration, Int64(exactly: scaled) ?? map.timelineDuration)
        // Several source ticks can share a playback boundary. Keep fine edits
        // if the handle didn't move. Dragging past an edge always reaches it.
        if elapsed == offset(side), (0...1).contains(timelineFraction) { return }
        guard let source = map.sourceBoundary(atTimelineTick: map.timelineStart + elapsed) else { return }
        setLength(side == .fadeIn ? source - map.sourceStart : map.sourceEnd - source, for: side)
    }

    private mutating func replace(gain: Int, fadeIn: Int64, fadeOut: Int64) {
        if let value = ClipAudioEnvelope(sourceStartTicks: map.sourceStart, sourceDurationTicks: map.sourceDuration,
                                         gainPercent: gain, fadeInTicks: fadeIn, fadeOutTicks: fadeOut) {
            draft = value
        }
    }
}
