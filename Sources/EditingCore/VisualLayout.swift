import Foundation

extension UnitRegion: Codable {
    private enum CodingKeys: String, CodingKey { case x, y, width, height }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let x = try c.decode(Double.self, forKey: .x)
        let y = try c.decode(Double.self, forKey: .y)
        let width = try c.decode(Double.self, forKey: .width)
        let height = try c.decode(Double.self, forKey: .height)
        guard let region = Self(x: x, y: y, width: width, height: height) else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                debugDescription: "Expected a finite, nonempty region within normalized bounds."))
        }
        self = region
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(x, forKey: .x)
        try c.encode(y, forKey: .y)
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
    }
}

/// Source regions use the same normalized, display-oriented top-left coordinates
/// as UnitRegion. With only a primary region, render that crop to the canvas.
/// With a webcam region, both views sample the same source frame in sync:
/// auxiliary windows share an upper band; primary occupies the rest.
/// Legacy two-zone layouts retain their exact single-webcam geometry.
/// Audio is not duplicated. Source regions may overlap deliberately.
public struct ClipVisualLayout: Codable, Equatable, Sendable {
    public let primary: UnitRegion
    public let webcam: UnitRegion?
    public let cameraFraction: Double
    public static let maximumExtraWindows = 2
    public let extraWindows: [UnitRegion]
    public var upperWindows: [UnitRegion] { webcam.map { [$0] + extraWindows } ?? [] }
    public var sourceRegions: [UnitRegion] { [primary] + upperWindows }

    public init?(primary: UnitRegion = .full, webcam: UnitRegion? = nil,
                 cameraFraction: Double = 0.30, extraWindows: [UnitRegion] = []) {
        guard cameraFraction.isFinite, cameraFraction > 0, cameraFraction < 1,
              extraWindows.count <= Self.maximumExtraWindows,
              webcam != nil || extraWindows.isEmpty else { return nil }
        self.primary = primary
        self.webcam = webcam
        self.cameraFraction = cameraFraction
        self.extraWindows = extraWindows
    }

    /// Reorder upper cells without re-normalizing their source rectangles.
    /// The primary region, row height and single source clock are unchanged.
    public func movingUpperWindow(from: Int, to: Int) -> Self? {
        var windows = upperWindows
        guard windows.indices.contains(from), windows.indices.contains(to),
              from != to else { return nil }
        let source = windows.remove(at: from)
        windows.insert(source, at: to)
        return Self(primary: primary, webcam: windows.first,
                    cameraFraction: cameraFraction, extraWindows: Array(windows.dropFirst()))
    }

    /// Keep a valid MultiView layout: removing the last upper cell is the
    /// separate Single crop operation, not a side effect of this control.
    public func removingUpperWindow(at index: Int) -> Self? {
        var windows = upperWindows
        guard windows.count > 1, windows.indices.contains(index) else { return nil }
        windows.remove(at: index)
        return Self(primary: primary, webcam: windows.first,
                    cameraFraction: cameraFraction, extraWindows: Array(windows.dropFirst()))
    }

    private enum CodingKeys: String, CodingKey { case primary, webcam, cameraFraction, extraWindows }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let primary = try c.decode(UnitRegion.self, forKey: .primary)
        let webcam = try c.decodeIfPresent(UnitRegion.self, forKey: .webcam)
        let fraction = try c.decode(Double.self, forKey: .cameraFraction)
        var extras: [UnitRegion] = []
        if c.contains(.extraWindows) {
            var values = try c.nestedUnkeyedContainer(forKey: .extraWindows)
            while !values.isAtEnd {
                guard extras.count < Self.maximumExtraWindows else {
                    throw DecodingError.dataCorruptedError(forKey:.extraWindows,in:c,debugDescription:"Too many source windows.")
                }
                extras.append(try values.decode(UnitRegion.self))
            }
            guard !extras.isEmpty else {
                throw DecodingError.dataCorruptedError(forKey:.extraWindows,in:c,debugDescription:"Omit empty source windows.")
            }
        }
        guard let layout = Self(primary: primary, webcam: webcam, cameraFraction: fraction, extraWindows:extras) else {
            throw DecodingError.dataCorruptedError(forKey: .cameraFraction, in: c,
                debugDescription: "Expected a finite camera fraction strictly between zero and one.")
        }
        self = layout
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(primary, forKey: .primary)
        try c.encodeIfPresent(webcam, forKey: .webcam)
        try c.encode(cameraFraction, forKey: .cameraFraction)
        if !extraWindows.isEmpty { try c.encode(extraWindows, forKey:.extraWindows) }
    }
}
