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
/// webcam above, primary below, with the webcam given cameraFraction of the height.
/// Audio is not duplicated. Source regions may overlap deliberately.
public struct ClipVisualLayout: Codable, Equatable, Sendable {
    public let primary: UnitRegion
    public let webcam: UnitRegion?
    public let cameraFraction: Double

    public init?(primary: UnitRegion = .full, webcam: UnitRegion? = nil,
                 cameraFraction: Double = 0.30) {
        guard cameraFraction.isFinite, cameraFraction > 0, cameraFraction < 1 else { return nil }
        self.primary = primary
        self.webcam = webcam
        self.cameraFraction = cameraFraction
    }

    private enum CodingKeys: String, CodingKey { case primary, webcam, cameraFraction }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let primary = try c.decode(UnitRegion.self, forKey: .primary)
        let webcam = try c.decodeIfPresent(UnitRegion.self, forKey: .webcam)
        let fraction = try c.decode(Double.self, forKey: .cameraFraction)
        guard let layout = Self(primary: primary, webcam: webcam, cameraFraction: fraction) else {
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
    }
}
