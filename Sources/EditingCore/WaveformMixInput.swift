// SPDX-License-Identifier: MIT
import Foundation

/// Strict manual entry for the mixer's existing linear gain and source clock.
/// A dot or comma is a decimal separator. Grouping and unit suffixes are invalid.
public enum WaveformMixInput {
    public enum Unit: String, Sendable {
        case percent, decibels, seconds, ticks
    }

    /// Convert dB of amplitude to the nearest stored percentage. Only
    /// percent entry can express zero gain, since -40 dB is still 1%.
    public static func gainPercent(_ text: String, unit: Unit) -> Int? {
        switch unit {
        case .percent:
            guard let value = Number(text), value.whole <= 100 else { return nil }
            return Int(value.whole)
        case .decibels:
            guard let value = Number(text, places: 2, allowMinus: true),
                  value.negative || (value.whole == 0 && value.fraction == 0),
                  value.whole < 40 || (value.whole == 40 && value.fraction == 0) else { return nil }
            let attenuation = Double(value.whole) + Double(value.fraction) / Double(value.divisor)
            return Int((100 * pow(10.0, -attenuation / 20)).rounded())
        case .seconds, .ticks:
            return nil
        }
    }

    /// Reject durations past the cut before rounding to the nearest source
    /// tick. A tie rounds up. All time arithmetic stays exact above 2^53.
    public static func sourceTicks(_ text: String, unit: Unit, maximum: Int64) -> Int64? {
        guard maximum >= 0 else { return nil }
        switch unit {
        case .ticks:
            guard let value = Number(text), value.whole <= maximum else { return nil }
            return value.whole
        case .seconds:
            let rate = Int64(Project.timescale)
            guard let value = Number(text, places: 6), value.whole <= maximum / rate else { return nil }
            let base = value.whole * rate
            let numerator = value.fraction * rate
            // The fraction is under one second. Capping the remaining
            // ticks here also prevents overflow at Int64.max.
            let room = min(rate, maximum - base)
            guard numerator <= room * value.divisor else { return nil }
            return base + (numerator + value.divisor / 2) / value.divisor
        case .percent, .decibels:
            return nil
        }
    }

    private struct Number {
        let negative: Bool
        let whole: Int64
        let fraction: Int64
        let divisor: Int64

        init?(_ text: String, places: Int = 0, allowMinus: Bool = false) {
            // Bound pasted text before trimming or splitting it.
            guard text.utf8.prefix(65).count <= 64 else { return nil }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let minus = value.first == "-" || value.first == "−"
            guard !minus || allowMinus else { return nil }
            let parts = value.dropFirst(minus ? 1 : 0).split(omittingEmptySubsequences: false) {
                $0 == "." || $0 == ","
            }
            guard (1...2).contains(parts.count), let whole = Self.digits(parts[0]) else { return nil }
            self.negative = minus
            self.whole = whole
            if parts.count == 2 {
                guard parts[1].utf8.count <= places, let fraction = Self.digits(parts[1]) else { return nil }
                self.fraction = fraction
                self.divisor = parts[1].utf8.reduce(Int64(1)) { value, _ in value * 10 }
            } else {
                self.fraction = 0
                self.divisor = 1
            }
        }

        private static func digits(_ part: Substring) -> Int64? {
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(part)
        }
    }
}
