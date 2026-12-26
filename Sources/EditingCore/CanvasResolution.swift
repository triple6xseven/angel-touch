import Foundation

/// Exact even output dimensions with an UHD 8K pixel budget. Portrait and
/// other aspect ratios are allowed within the same bound; no hidden upscale.
public struct CanvasResolution: Equatable, Sendable {
    public static let maximumSide = 7680
    public static let maximumPixels = 7680 * 4320
    public let width: Int
    public let height: Int

    public init?(width: Int, height: Int) {
        guard width >= 2, height >= 2,
              width <= Self.maximumSide, height <= Self.maximumSide,
              width.isMultiple(of: 2), height.isMultiple(of: 2),
              width * height <= Self.maximumPixels else { return nil }
        self.width = width
        self.height = height
    }

    public var maximumDimension: Int { max(width, height) }
    public var exceedsUHD: Bool { maximumDimension > 4096 || width * height > 3840 * 2160 }

    /// Keep the composition geometry in project pixels. Only AVPlayer's
    /// local presentation surface is scaled; export always uses scale 1.
    public var previewScale: Double { min(1, 1920 / Double(maximumDimension)) }

    public static func standard(shortSide: Int, portrait: Bool) -> CanvasResolution? {
        guard [720, 1080, 1440, 2160, 4320].contains(shortSide) else { return nil }
        let long = shortSide * 16 / 9
        return CanvasResolution(width: portrait ? shortSide : long,
                                height: portrait ? long : shortSide)
    }
}
