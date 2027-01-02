// SPDX-License-Identifier: MIT
import Foundation

/// A choice of analysis over shared source observations; not part of the evidence.
public enum EditingProfile: String, Codable, Equatable, Sendable {
    case highlights
    case motionPicks
    case removeSilence
    /// Opt-in, fresh local game-event OCR combined with the reusable base tape.
    case gameEvents
}

/// A bounded, immutable, versioned record of local media observations. It stores
/// only the supplied timestamp/channel scalars, never frames, voice, or OCR text.
/// Nil is unknown, not zero. Duplicate timestamps and original order are retained.
/// The tape does not resample, infer missing evidence, or attach a policy verdict.
public struct EvidenceTape: Codable, Equatable, Sendable {
    public static let formatVersion = 1
    public static let maximumDuration: Double = 900
    public static let maximumSamples = 7200

    public let duration: Double
    private let rows: [Row]

    public var samples: [HighlightSample] { rows.map(\.sample) }

    /// The caller must independently verify source identity, algorithm and
    /// range via its cache key. Preserve every unknown row in original order.
    /// A tape with no measured motion is not a reason to skip a fresh decode.
    public func reusableMotionRows(exactDuration: Double) -> [HighlightSample]? {
        guard duration == exactDuration,
              rows.contains(where: { $0.sceneActivity != nil }),
              rows.allSatisfy({ $0.audioRMS == nil && $0.textEvidence == nil })
        else { return nil }
        return samples
    }

    public init?(duration: Double, samples: [HighlightSample]) {
        guard Self.validDuration(duration), samples.count <= Self.maximumSamples else { return nil }
        var checked: [Row] = []
        checked.reserveCapacity(samples.count)
        for sample in samples {
            let row = Row(sample)
            guard row.isValid(duration: duration) else { return nil }
            checked.append(row)
        }
        self.duration = duration
        self.rows = checked
    }

    private struct Row: Codable, Equatable, Sendable {
        let time: Double
        let audioRMS: Double?
        let sceneActivity: Double?
        let textEvidence: Double?

        init(_ sample: HighlightSample) {
            time = sample.time
            audioRMS = sample.audioRMS
            sceneActivity = sample.sceneActivity
            textEvidence = sample.textEvidence
        }

        var sample: HighlightSample {
            HighlightSample(time: time, audioRMS: audioRMS,
                            sceneActivity: sceneActivity, textEvidence: textEvidence)
        }

        func isValid(duration: Double) -> Bool {
            guard time.isFinite, time >= 0, time < duration else { return false }
            func valid(_ value: Double?) -> Bool {
                guard let value else { return true }
                return value.isFinite && (0...1).contains(value)
            }
            return valid(audioRMS) && valid(sceneActivity) && valid(textEvidence)
        }
    }

    private static func validDuration(_ duration: Double) -> Bool {
        duration.isFinite && duration > 0 && duration <= maximumDuration
    }

    private enum CodingKeys: String, CodingKey { case version, duration, samples }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .version) == Self.formatVersion else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: c,
                debugDescription: "Unsupported evidence tape version.")
        }
        let duration = try c.decode(Double.self, forKey: .duration)
        guard Self.validDuration(duration) else {
            throw DecodingError.dataCorruptedError(forKey: .duration, in: c,
                debugDescription: "Expected a finite duration in (0, 900] seconds.")
        }

        // Bound our decoded row allocation and work even when count is unknown.
        var input = try c.nestedUnkeyedContainer(forKey: .samples)
        var checked: [Row] = []
        if let count = input.count {
            guard count >= 0, count <= Self.maximumSamples else {
                throw DecodingError.dataCorruptedError(in: input,
                    debugDescription: "Too many observations in evidence tape.")
            }
            checked.reserveCapacity(count)
        }
        while !input.isAtEnd {
            guard checked.count < Self.maximumSamples else {
                throw DecodingError.dataCorruptedError(in: input,
                    debugDescription: "Too many observations in evidence tape.")
            }
            let row = try input.decode(Row.self)
            guard row.isValid(duration: duration) else {
                throw DecodingError.dataCorruptedError(in: input,
                    debugDescription: "Observation time or channel is outside its valid range.")
            }
            checked.append(row)
        }
        self.duration = duration
        self.rows = checked
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.formatVersion, forKey: .version)
        try c.encode(duration, forKey: .duration)
        try c.encode(rows, forKey: .samples)
    }
}
