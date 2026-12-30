// SPDX-License-Identifier: MIT

/// Display-only luma occupancy for the fixed, bounded SDR RGBA sample.
/// Alpha is an admission condition, not a luminance measurement. Distinguish
/// unknown data from a valid sample with no fully opaque pixels.
public enum VisionLumaHistogram: Equatable, Sendable {
    public static let columns = 128
    public static let rows = 72
    public static let levels = 64
    public static let byteCount = columns * rows * 4

    case unavailable
    case noOpaquePixels
    case measured(bins: [UInt16], opaquePixels: Int)

    public static func measure(rgba: [UInt8]) -> Self {
        guard rgba.count == byteCount else { return .unavailable }
        var result = [UInt16](repeating: 0, count: columns * levels)
        var opaque = 0
        for y in 0..<rows {
            for x in 0..<columns {
                let p = (y * columns + x) * 4
                guard rgba[p + 3] == 255 else { continue }
                // Integer Rec. 709 luma coefficients on the encoded sRGB
                // sample, not linear luminance or calibrated video levels.
                let weighted = 2126 * Int(rgba[p]) + 7152 * Int(rgba[p + 1]) + 722 * Int(rgba[p + 2])
                let level = weighted * (levels - 1) / 2_550_000
                result[x * levels + level] += 1
                opaque += 1
            }
        }
        return opaque == 0 ? .noOpaquePixels : .measured(bins: result, opaquePixels: opaque)
    }
}
