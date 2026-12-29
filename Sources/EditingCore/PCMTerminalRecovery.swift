// SPDX-License-Identifier: MIT
import Foundation

/// Only a small terminal hole that belongs entirely to one unscaled source
/// span may be reread independently. Interior gaps, overlapping lanes and
/// time-stretched suffixes remain hard errors.
public enum PCMTerminalRecovery {
    public static let maximumFrames: Int64 = 2048

    public static func eligible(suffix: Range<Int64>, expected: [Range<Int64>],
                                source: Range<Int64>, target: Range<Int64>) -> Bool {
        guard suffix.lowerBound > 0, !suffix.isEmpty,
              suffix.count <= maximumFrames, source.lowerBound >= 0,
              target.lowerBound >= 0, !source.isEmpty, !target.isEmpty,
              source.count == target.count,
              target.lowerBound <= suffix.lowerBound,
              suffix.upperBound == target.upperBound else { return false }
        let overlaps = expected.filter { max(suffix.lowerBound, $0.lowerBound) < min(suffix.upperBound, $0.upperBound) }
        return overlaps.count == 1 && overlaps[0].lowerBound <= suffix.lowerBound && suffix.upperBound <= overlaps[0].upperBound
    }
    /// The half-open source interval corresponding to the exact output suffix.
    /// No nearest-sample guesses or extrapolation across a rate boundary.
    public static func sourceWindow(suffix: Range<Int64>, source: Range<Int64>,
                                    target: Range<Int64>) -> Range<Int64>? {
        guard eligible(suffix: suffix, expected: [target], source: source, target: target)
        else { return nil }
        return (source.lowerBound + (suffix.lowerBound - target.lowerBound))..<source.upperBound
    }

}
