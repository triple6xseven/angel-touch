import Foundation

/// Linear-amplitude gain and fades anchored to an absolute source interval.
/// The anchor is deliberately independent of the current clip's trimmed range:
/// edits restrict the audible waveform rather than restart or rescale its fades.
/// A nil envelope on Clip is unity gain with no fades.
public struct ClipAudioEnvelope: Codable, Equatable, Sendable {
    public let sourceStartTicks: Int64
    public let sourceDurationTicks: Int64
    public let gainPercent: Int
    public let fadeInTicks: Int64
    public let fadeOutTicks: Int64

    public init?(sourceStartTicks: Int64, sourceDurationTicks: Int64,
                 gainPercent: Int, fadeInTicks: Int64, fadeOutTicks: Int64) {
        guard sourceStartTicks >= 0, sourceDurationTicks > 0,
              sourceStartTicks <= Int64.max - sourceDurationTicks,
              (0...100).contains(gainPercent),
              fadeInTicks >= 0, fadeInTicks <= sourceDurationTicks,
              fadeOutTicks >= 0, fadeOutTicks <= sourceDurationTicks - fadeInTicks
        else { return nil }
        self.sourceStartTicks = sourceStartTicks
        self.sourceDurationTicks = sourceDurationTicks
        self.gainPercent = gainPercent
        self.fadeInTicks = fadeInTicks
        self.fadeOutTicks = fadeOutTicks
    }

    /// The closed right boundary is also a valid ramp evaluation point, even
    /// though a clip's playable source samples form a half-open interval.
    public var sourceEndTicks: Int64 { sourceStartTicks + sourceDurationTicks }

    /// Sorted unique absolute source ticks at which a linear segment begins or
    /// ends. Always includes both anchor endpoints, even for a constant/mute.
    public var breakpointTicks: [Int64] {
        var ticks = [sourceStartTicks]
        let fadeInEnd = sourceStartTicks + fadeInTicks
        let fadeOutStart = sourceEndTicks - fadeOutTicks
        if fadeInEnd > sourceStartTicks { ticks.append(fadeInEnd) }
        if fadeOutStart > fadeInEnd { ticks.append(fadeOutStart) }
        if sourceEndTicks > (ticks.last ?? sourceStartTicks) { ticks.append(sourceEndTicks) }
        return ticks
    }

    /// Gain is normalized linear amplitude (not decibels), evaluated at a
    /// possibly fractional absolute source tick. Unknown/nonfinite/outside
    /// values are silent. Use the exact integer overload below when source
    /// positions may exceed Double's integer precision (2^53).
    public func gain(atSourceTick tick: Double) -> Double {
        guard tick.isFinite, tick >= 0 else { return 0 }
        let whole = tick.rounded(.down)
        guard let integer = Int64(exactly: whole),
              integer >= sourceStartTicks, integer <= sourceEndTicks
        else { return 0 }
        let fraction = tick - whole
        guard integer < sourceEndTicks || fraction == 0 else { return 0 }
        return gain(relativeWholeTicks: integer - sourceStartTicks, fraction: fraction)
    }

    /// Exact integer source positions, including Int64.max when it is a
    /// validated anchor endpoint. Subtraction is performed before converting
    /// to Double so nearby knots do not collapse at large absolute offsets.
    public func gain(atExactSourceTick tick: Int64) -> Double {
        guard tick >= sourceStartTicks, tick <= sourceEndTicks else { return 0 }
        return gain(relativeWholeTicks: tick - sourceStartTicks, fraction: 0)
    }

    private func gain(relativeWholeTicks whole: Int64, fraction: Double) -> Double {
        let base = Double(gainPercent) / 100
        if fadeInTicks > 0 && whole < fadeInTicks {
            let progress = (Double(whole) + fraction) / Double(fadeInTicks)
            return base * min(1, max(0, progress))
        }
        let remaining = sourceDurationTicks - whole
        if fadeOutTicks > 0 && remaining <= fadeOutTicks {
            let progress = (Double(remaining) - fraction) / Double(fadeOutTicks)
            return base * min(1, max(0, progress))
        }
        return base
    }

    private enum CodingKeys: String, CodingKey {
        case sourceStartTicks, sourceDurationTicks, gainPercent, fadeInTicks, fadeOutTicks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let start = try c.decode(Int64.self, forKey: .sourceStartTicks)
        let duration = try c.decode(Int64.self, forKey: .sourceDurationTicks)
        let gain = try c.decode(Int.self, forKey: .gainPercent)
        let fadeIn = try c.decode(Int64.self, forKey: .fadeInTicks)
        let fadeOut = try c.decode(Int64.self, forKey: .fadeOutTicks)
        guard let envelope = Self(sourceStartTicks: start, sourceDurationTicks: duration,
                                  gainPercent: gain, fadeInTicks: fadeIn, fadeOutTicks: fadeOut)
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                debugDescription: "Expected a valid source range, 0–100% gain and nonoverlapping fades."))
        }
        self = envelope
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(sourceStartTicks, forKey: .sourceStartTicks)
        try c.encode(sourceDurationTicks, forKey: .sourceDurationTicks)
        try c.encode(gainPercent, forKey: .gainPercent)
        try c.encode(fadeInTicks, forKey: .fadeInTicks)
        try c.encode(fadeOutTicks, forKey: .fadeOutTicks)
    }
}

public extension Project {
    /// Change only the gain of a selected source-anchored envelope. Unlike
    /// editing fade lengths, this must not restart fades after splits/trims.
    mutating func setAudioGain(clipID: UUID, gainPercent: Int) throws {
        guard let index = clips.firstIndex(where: { $0.id == clipID }),
              let asset = assets.first(where: { $0.id == clips[index].assetID })
        else { throw TimelineError.missingClip }
        let clip = clips[index]
        guard asset.kind != .image else { throw TimelineError.audioEnvelopeOnImage }
        guard !clip.reversed else { throw TimelineError.audioEnvelopeOnReversedClip }
        let old = clip.audioEnvelope
        guard let envelope = ClipAudioEnvelope(sourceStartTicks: old?.sourceStartTicks ?? clip.sourceStartTicks,
                sourceDurationTicks: old?.sourceDurationTicks ?? clip.sourceDurationTicks,
                gainPercent: gainPercent, fadeInTicks: old?.fadeInTicks ?? 0, fadeOutTicks: old?.fadeOutTicks ?? 0)
        else { throw TimelineError.invalidAudioEnvelope }
        var candidate = self
        candidate.clips[index].audioEnvelope = gainPercent == 100 && envelope.fadeInTicks == 0 &&
            envelope.fadeOutTicks == 0 ? nil : envelope
        try candidate.validate()
        self = candidate
    }
}
