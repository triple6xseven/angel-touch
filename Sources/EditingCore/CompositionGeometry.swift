// Display-oriented, top-left coordinates throughout. Apply the source track's
// display transform before using these mappings (including portrait captures).
import Foundation

/// A nonempty rectangle wholly inside a normalized image or canvas.
public struct UnitRegion: Equatable, Sendable {
    public let x, y, width, height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard [x, y, width, height].allSatisfy(\.isFinite),
              x >= 0, y >= 0, width > 0, height > 0,
              x + width <= 1, y + height <= 1,
              x + width > x, y + height > y else { return nil }
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    private init(full: Void) { x = 0; y = 0; width = 1; height = 1 }
    public static let full = UnitRegion(full: ())
}

/// A proposed layer frame in normalized canvas coordinates. May cross a canvas edge.
public struct CanvasFrame: Equatable, Sendable {
    public let x, y, width, height: Double

    public init?(x: Double, y: Double, width: Double, height: Double) {
        guard [x, y, width, height, x + width, y + height].allSatisfy(\.isFinite),
              width > 0, height > 0, x + width > x, y + height > y else { return nil }
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public struct EditingSize: Equatable, Sendable {
    public let width, height: Int
    public init?(width: Int, height: Int) {
        guard width > 0, height > 0 else { return nil }
        self.width = width; self.height = height
    }
}

public enum LayerScaling: Sendable { case fit, fill }

/// Axis-aligned source and destination rectangles after scaling and clipping.
/// When mirrored, the LEFT of destination reads from the RIGHT of source.
public struct PlacedRegion: Equatable, Sendable {
    public let source, destination: UnitRegion
    public let mirrored: Bool
}

public struct LayoutLayer: Equatable, Sendable {
    public enum Role: Equatable, Sendable { case webcam, gameplay }
    public let role: Role
    public let source: UnitRegion
    public let destination: CanvasFrame
}

public enum CompositionGeometry {
    /// Returns only the visible portion. Fit leaves bars for the caller's
    /// background; fill center-crops the selected source. Rectangles can be
    /// fractional; the rasterizer samples pixel centers, not rounded corners.
    public static func place(
        source: UnitRegion, sourceSize: EditingSize,
        destination: CanvasFrame, canvasSize: EditingSize,
        mode: LayerScaling = .fill, mirrored: Bool = false
    ) -> PlacedRegion? {
        var sx = source.x, sy = source.y, sw = source.width, sh = source.height
        var dx = destination.x, dy = destination.y
        var dw = destination.width, dh = destination.height
        let imageAspect = (sw * Double(sourceSize.width)) / (sh * Double(sourceSize.height))
        let frameAspect = (dw * Double(canvasSize.width)) / (dh * Double(canvasSize.height))
        guard imageAspect.isFinite, frameAspect.isFinite,
              imageAspect > 0, frameAspect > 0 else { return nil }

        switch mode {
        case .fill:
            if imageAspect > frameAspect {
                let w = sw * (frameAspect / imageAspect); sx += (sw - w) / 2; sw = w
            } else {
                let h = sh * (imageAspect / frameAspect); sy += (sh - h) / 2; sh = h
            }
        case .fit:
            if imageAspect > frameAspect {
                let h = dh * (frameAspect / imageAspect); dy += (dh - h) / 2; dh = h
            } else {
                let w = dw * (imageAspect / frameAspect); dx += (dw - w) / 2; dw = w
            }
        }

        // Clip the already-positioned destination. Clamping before aspect
        // correction would stretch the image when the layer leaves the canvas.
        let left = max(0, dx), top = max(0, dy)
        let right = min(1, dx + dw), bottom = min(1, dy + dh)
        guard left < right, top < bottom,
              let dest = UnitRegion(x: left, y: top, width: right - left, height: bottom - top)
        else { return nil }

        func unit(_ n: Double) -> Double { max(0, min(1, n)) }
        let u0 = unit((left - dx) / dw), u1 = unit((right - dx) / dw)
        let v0 = unit((top - dy) / dh), v1 = unit((bottom - dy) / dh)
        let minX = max(source.x, sx + (mirrored ? 1 - u1 : u0) * sw)
        let maxX = min(source.x + source.width, sx + (mirrored ? 1 - u0 : u1) * sw)
        let minY = max(source.y, sy + v0 * sh)
        let maxY = min(source.y + source.height, sy + v1 * sh)
        guard let visible = UnitRegion(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        else { return nil }
        return PlacedRegion(source: visible, destination: dest, mirrored: mirrored)
    }

    /// One shared integer output grid, equally divided across the upper row.
    /// No seams, overlaps or empty cells (including odd canvas widths).
    public static func stackedViews(layout: ClipVisualLayout, canvasSize: EditingSize) -> [LayoutLayer]? {
        let windows = layout.upperWindows
        guard !windows.isEmpty, canvasSize.width >= windows.count,
              let boundary = Int(exactly: (layout.cameraFraction * Double(canvasSize.height)).rounded()),
              boundary > 0, boundary < canvasSize.height else { return nil }
        let fraction = Double(boundary) / Double(canvasSize.height)
        let baseWidth = canvasSize.width / windows.count
        let remainder = canvasSize.width % windows.count
        var left = 0
        var result: [LayoutLayer] = []
        for (index, region) in windows.enumerated() {
            let width = baseWidth + (index < remainder ? 1 : 0)
            guard let frame = CanvasFrame(x: Double(left) / Double(canvasSize.width),
                y: 0, width: Double(width) / Double(canvasSize.width), height: fraction) else { return nil }
            result.append(LayoutLayer(role:.webcam, source:region, destination:frame))
            left += width
        }
        guard left == canvasSize.width,
              let primary = CanvasFrame(x:0,y:fraction,width:1,height:1-fraction) else { return nil }
        result.append(LayoutLayer(role:.gameplay,source:layout.primary,destination:primary))
        return result
    }

    /// Two independent views of the SAME time-synchronized source. Only one
    /// audio track should be used. The caller chooses both input crop regions.
    public static func portraitStack(
        webcam: UnitRegion, gameplay: UnitRegion = .full, cameraFraction: Double = 0.30
    ) -> [LayoutLayer]? {
        guard cameraFraction.isFinite, cameraFraction > 0, cameraFraction < 1,
              let camera = CanvasFrame(x: 0, y: 0, width: 1, height: cameraFraction),
              let game = CanvasFrame(x: 0, y: cameraFraction, width: 1, height: 1 - cameraFraction)
        else { return nil }
        return [
            LayoutLayer(role: .webcam, source: webcam, destination: camera),
            LayoutLayer(role: .gameplay, source: gameplay, destination: game)
        ]
    }
}

/// Portable green-screen reference, using straight (not premultiplied)
/// display RGB values in 0...1. It is an opacity matte, not a despill filter.
/// Neutral/barely-green pixels are retained; dark noise is not treated as a key.
public struct ChromaKeySettings: Codable, Equatable, Sendable {
    public let lowDominance, highDominance, shadowFloor: Double
    public init?(lowDominance: Double, highDominance: Double, shadowFloor: Double) {
        guard [lowDominance, highDominance, shadowFloor].allSatisfy(\.isFinite),
              lowDominance >= 0, lowDominance < highDominance, highDominance <= 1,
              shadowFloor >= 0, shadowFloor < 1 else { return nil }
        self.lowDominance = lowDominance
        self.highDominance = highDominance
        self.shadowFloor = shadowFloor
    }

    private init(standard: Void) { lowDominance = 0.08; highDominance = 0.36; shadowFloor = 0.06 }
    public static let standard = ChromaKeySettings(standard: ())

    public func outputAlpha(red: Double, green: Double, blue: Double, alpha: Double = 1) -> Double? {
        guard [red, green, blue, alpha].allSatisfy({ $0.isFinite && (0...1).contains($0) })
        else { return nil }
        func smooth(_ value: Double, _ lo: Double, _ hi: Double) -> Double {
            let t = min(1, max(0, (value - lo) / (hi - lo)))
            return t * t * (3 - 2 * t)
        }
        let chroma = smooth(green - max(red, blue), lowDominance, highDominance)
        let light = smooth(green, shadowFloor, min(1, shadowFloor + 0.10))
        return alpha * (1 - chroma * light)
    }
    /// The native compositor's working space is linear SDR. Convert back
    /// into display RGB before applying the existing reference threshold.
    public func outputAlphaLinear(red: Double, green: Double, blue: Double, alpha: Double = 1) -> Double? {
        guard [red, green, blue, alpha].allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return nil }
        func display(_ x: Double) -> Double {
            x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055
        }
        return outputAlpha(red: display(red), green: display(green), blue: display(blue), alpha: alpha)
    }

    private enum CodingKeys: String, CodingKey { case lowDominance, highDominance, shadowFloor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(lowDominance: try c.decode(Double.self, forKey: .lowDominance),
                               highDominance: try c.decode(Double.self, forKey: .highDominance),
                               shadowFloor: try c.decode(Double.self, forKey: .shadowFloor)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                debugDescription: "Invalid green screen matte limits"))
        }
        self = value
    }

}
