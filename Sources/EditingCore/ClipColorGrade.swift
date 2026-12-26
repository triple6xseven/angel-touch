// SPDX-License-Identifier: MIT
import Foundation

/// Non-destructive color controls for linear SDR RGB. The four values are
/// quantized editor settings, not baked pixels or a platform-specific filter.
public struct ClipColorGrade: Codable, Equatable, Sendable {
    public let exposureQuarterStops: Int
    public let contrastPercent: Int
    public let saturationPercent: Int
    public let warmthPercent: Int

    public init?(exposureQuarterStops: Int, contrastPercent: Int,
                 saturationPercent: Int, warmthPercent: Int) {
        guard (-8...8).contains(exposureQuarterStops),
              (50...150).contains(contrastPercent),
              (0...200).contains(saturationPercent),
              (-50...50).contains(warmthPercent)
        else { return nil }
        self.init(validatedExposure: exposureQuarterStops, contrastPercent: contrastPercent,
                  saturationPercent: saturationPercent, warmthPercent: warmthPercent)
    }

    private init(validatedExposure: Int, contrastPercent: Int,
                 saturationPercent: Int, warmthPercent: Int) {
        self.exposureQuarterStops = validatedExposure
        self.contrastPercent = contrastPercent
        self.saturationPercent = saturationPercent
        self.warmthPercent = warmthPercent
    }

    public static let neutral = Self(validatedExposure: 0, contrastPercent: 100,
                                     saturationPercent: 100, warmthPercent: 0)
    public var isNeutral: Bool { self == Self.neutral }

    public struct Row: Equatable, Sendable {
        public let r: Double
        public let g: Double
        public let b: Double
        public let bias: Double

        fileprivate func apply(r: Double, g: Double, b: Double) -> Double {
            self.r * r + self.g * g + self.b * b + bias
        }
    }

    public struct Matrix: Equatable, Sendable {
        public let red: Row
        public let green: Row
        public let blue: Row
    }

    /// One affine transform: linear white balance, exposure, Rec.709 luma
    /// saturation and contrast about 18% linear gray, in that order. No
    /// intermediate clamp; the renderer clamps only the final RGB output and
    /// preserves alpha independently. A neutral grade yields exact identity.
    public var matrix: Matrix {
        if isNeutral {
            return Matrix(red: Row(r: 1, g: 0, b: 0, bias: 0),
                          green: Row(r: 0, g: 1, b: 0, bias: 0),
                          blue: Row(r: 0, g: 0, b: 1, bias: 0))
        }
        let exposure = pow(2.0, Double(exposureQuarterStops) / 4)
        let warmth = Double(warmthPercent) / 200
        let contrast = Double(contrastPercent) / 100
        let saturation = Double(saturationPercent) / 100
        let redScale = exposure * (1 + warmth) * contrast
        let greenScale = exposure * contrast
        let blueScale = exposure * (1 - warmth) * contrast
        // The saturation operator mixes every output towards the same linear
        // luminance; multiplying its columns composes diagonal WB/exposure.
        let lr = (1 - saturation) * 0.2126
        let lg = (1 - saturation) * 0.7152
        let lb = (1 - saturation) * 0.0722
        let bias = 0.18 * (1 - contrast)
        return Matrix(
            red: Row(r: (saturation + lr) * redScale, g: lg * greenScale,
                     b: lb * blueScale, bias: bias),
            green: Row(r: lr * redScale, g: (saturation + lg) * greenScale,
                       b: lb * blueScale, bias: bias),
            blue: Row(r: lr * redScale, g: lg * greenScale,
                      b: (saturation + lb) * blueScale, bias: bias))
    }

    /// Platform-independent reference for finite linear SDR inputs. Neutral
    /// leaves every in-range input exactly unchanged; other grades use the
    /// affine matrix followed by a single clamp to [0,1]. Nonfinite inputs
    /// return black rather than propagate invalid values into test/render data.
    public func outputRGB(r: Double, g: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        guard r.isFinite, g.isFinite, b.isFinite else { return (0, 0, 0) }
        if isNeutral { return (Self.clamp(r), Self.clamp(g), Self.clamp(b)) }
        let m = matrix
        return (Self.clamp(m.red.apply(r: r, g: g, b: b)),
                Self.clamp(m.green.apply(r: r, g: g, b: b)),
                Self.clamp(m.blue.apply(r: r, g: g, b: b)))
    }

    private static func clamp(_ value: Double) -> Double {
        if value.isNaN || value < 0 { return 0 }
        if value > 1 { return 1 }
        return value
    }

    private enum CodingKeys: String, CodingKey {
        case exposureQuarterStops, contrastPercent, saturationPercent, warmthPercent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let exposure = try c.decode(Int.self, forKey: .exposureQuarterStops)
        let contrast = try c.decode(Int.self, forKey: .contrastPercent)
        let saturation = try c.decode(Int.self, forKey: .saturationPercent)
        let warmth = try c.decode(Int.self, forKey: .warmthPercent)
        guard let grade = Self(exposureQuarterStops: exposure, contrastPercent: contrast,
                               saturationPercent: saturation, warmthPercent: warmth)
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                debugDescription: "Color grade controls are outside the supported SDR ranges."))
        }
        self = grade
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(exposureQuarterStops, forKey: .exposureQuarterStops)
        try c.encode(contrastPercent, forKey: .contrastPercent)
        try c.encode(saturationPercent, forKey: .saturationPercent)
        try c.encode(warmthPercent, forKey: .warmthPercent)
    }
}
