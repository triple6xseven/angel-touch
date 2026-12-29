// SPDX-License-Identifier: MIT
import Foundation

/// A render recipe for one copy, independent of the system playback level.
public struct SoundEqualizer: Equatable, Sendable {
    public static let bands: [Int] = [80, 250, 1_000, 3_000, 10_000]
    public let gainPercent: Int
    public let levels: [Int]

    public enum Issue: Error, Equatable, Sendable {
        case invalidSettings, unsupportedFormat, invalidSamples, closed
    }

    public init(gainPercent: Int, levels: [Int]) throws {
        guard (0...300).contains(gainPercent), levels.count == Self.bands.count,
              levels.allSatisfy({ (-12...12).contains($0) }) else { throw Issue.invalidSettings }
        self.gainPercent = gainPercent
        self.levels = levels
    }

    /// The sample peak ceiling still applies to a flat render.
    public var isFlat: Bool { gainPercent == 100 && levels.allSatisfy { $0 == 0 } }

    /// Keep a transition margin below Nyquist. A saved boost above this
    /// limit must be reset explicitly before rendering a lower-rate file.
    public static func availableBands(at sampleRate: Int) -> [Int] {
        guard (8_000...192_000).contains(sampleRate) else { return [] }
        return bands.filter { $0 * 100 <= sampleRate * 46 }
    }

    public func supported(at sampleRate: Int) -> Bool {
        let count = Self.availableBands(at: sampleRate).count
        return count > 0 && levels.dropFirst(count).allSatisfy { $0 == 0 }
    }
}
