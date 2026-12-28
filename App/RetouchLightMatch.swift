// SPDX-License-Identifier: MIT
import Foundation

/// A bounded photometric adjustment, not skin smoothing. A robust scalar
/// exposure gain preserves linear RGB ratios and texture; uncertain,
/// near-transparent, dark and near-clipping samples do not increase gain.
enum RetouchLightMatch {
    static let gainRange = 0.85...1.18
    private static let minimumLuma = 0.035

    private static let linearTable: [Double] = (0...255).map { component in
        let c = Double(component) / 255
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    static func linear(_ component: Int) -> Double {
        linearTable[min(255, max(0, component))]
    }

    static func luminance(r: Int, g: Int, b: Int) -> Double {
        0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    static func ratio(target: Double, donor: Double, targetAlpha: Int, donorAlpha: Int) -> Double? {
        guard targetAlpha >= 235, donorAlpha >= 235,
              target.isFinite, donor.isFinite, target >= minimumLuma, donor >= minimumLuma else { return nil }
        return target / donor
    }

    /// Median exposure ratio in log space with MAD rejection. A correction is
    /// optional; do not make a highly mismatched patch look deceptively good.
    static func gain(ratios: [Double], sampleCount: Int, donorPeak: Double) -> Double {
        guard ratios.count >= 12, sampleCount <= 32, sampleCount >= ratios.count,
              ratios.count * 4 >= sampleCount * 3,
              donorPeak.isFinite, (0...1).contains(donorPeak),
              ratios.allSatisfy({ $0.isFinite && $0 > 0 }) else { return 1 }
        func median(_ xs: [Double]) -> Double {
            let sorted = xs.sorted()
            let mid = sorted.count / 2
            return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
        }
        let stops = ratios.map { log2($0) }
        let center = median(stops)
        let mad = median(stops.map { abs($0 - center) })
        let ratio = exp2(center)
        let consistent = stops.filter { abs($0 - center) <= 0.14 }.count
        guard mad <= 0.10, consistent * 4 >= stops.count * 3,
              (0.75...1.30).contains(ratio) else { return 1 }
        var result = min(gainRange.upperBound, max(gainRange.lowerBound, ratio))
        if result > 1 {
            // Reserve a small SDR headroom on observed donor samples.
            if donorPeak > 0 { result = max(1, min(result, 0.98 / donorPeak)) }
        }
        return abs(result - 1) < 0.015 ? 1 : result
    }
}
