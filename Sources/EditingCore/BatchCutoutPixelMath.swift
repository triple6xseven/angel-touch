// SPDX-License-Identifier: MIT
import Foundation

/// Byte-exact premultiplied coverage arithmetic for a supported 8-bit RGB
/// raster. Native rendering still must independently verify actual decoded
/// source pixels, color profile, transformed matte, and resulting PNG.
public enum BatchCutoutPixelMath {
    public struct Pixel: Equatable, Sendable {
        public let red, green, blue, alpha: UInt8
        public init(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) {
            self.red = red; self.green = green; self.blue = blue; self.alpha = alpha
        }
        public var isPremultiplied: Bool { red <= alpha && green <= alpha && blue <= alpha }
    }

    @inlinable public static func multiplyCoverage(_ component: UInt8, _ mask: UInt8) -> UInt8 {
        UInt8((Int(component) * Int(mask) + 127) / 255)
    }
    public static func cutout(_ source: Pixel, matte: UInt8) -> Pixel? {
        guard source.isPremultiplied else { return nil }
        return .init(red: multiplyCoverage(source.red, matte), green: multiplyCoverage(source.green, matte),
                     blue: multiplyCoverage(source.blue, matte), alpha: multiplyCoverage(source.alpha, matte))
    }

    /// Let A be the actual cutout alpha, D its spatial dilation. Add exactly
    /// the new white coverage (D-A) to premultiplied RGB, with final alpha D.
    /// A conventional white source-over underlay at D instead inflates a
    /// uniform soft plateau (A=D=.5 would become .75). Preserve it here.
    public static func whiteOutline(_ cutout: Pixel, expandedAlpha: UInt8) -> Pixel? {
        guard cutout.isPremultiplied, expandedAlpha >= cutout.alpha else { return nil }
        let addition = expandedAlpha - cutout.alpha
        return .init(red: cutout.red + addition, green: cutout.green + addition,
                     blue: cutout.blue + addition, alpha: expandedAlpha)
    }
}

/// Integer EXIF mapping in top-left pixel coordinates. Rotations and mirrors
/// never interpolate a source pixel. All eight orientations, including the
/// two mirror/transposes with exchanged dimensions, share this contract.
public enum BatchCutoutEXIFOrientation: UInt32, CaseIterable, Sendable {
    case up = 1, upMirrored, down, downMirrored, leftMirrored, right, rightMirrored, left
    public var swapsAxes: Bool { rawValue >= 5 }

    @inlinable public func destinationIndex(x: Int, y: Int, width: Int, height: Int) -> Int? {
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              x >= 0, x < width, y >= 0, y < height else { return nil }
        switch self {
        case .up: return y * width + x
        case .upMirrored: return y * width + (width - 1 - x)
        case .down: return (height - 1 - y) * width + (width - 1 - x)
        case .downMirrored: return (height - 1 - y) * width + x
        case .leftMirrored: return x * height + y
        case .right: return x * height + (height - 1 - y)
        case .rightMirrored: return (width - 1 - x) * height + (height - 1 - y)
        case .left: return (width - 1 - x) * height + y
        }
    }
}
