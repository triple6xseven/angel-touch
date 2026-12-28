// SPDX-License-Identifier: MIT
import Foundation

/// Source-anchored, non-destructive picture effect. A timing envelope is
/// independent of the renderer and survives a clip split or speed edit.
public struct TimedPictureEffect: Codable, Equatable, Sendable {
    public enum Style: String, Codable, CaseIterable, Hashable, Sendable { case cinematicGlow, rgbSplit }
    public enum Envelope: String, Codable, CaseIterable, Hashable, Sendable { case steady, breathe }
    public let style: Style
    public let intensityPercent: Int
    public let envelope: Envelope
    public let sourceStart: Int64
    public let sourceDuration: Int64

    public init?(style: Style = .cinematicGlow, intensityPercent: Int, envelope: Envelope,
                 sourceStart: Int64, sourceDuration: Int64) {
        guard (1...100).contains(intensityPercent), sourceStart >= 0, sourceDuration > 0,
              !sourceStart.addingReportingOverflow(sourceDuration).overflow else { return nil }
        self.style = style
        self.intensityPercent = intensityPercent
        self.envelope = envelope
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
    }
    public var sourceEnd: Int64 { sourceStart + sourceDuration }

    /// The canonical clock maps timeline time to the original source.
    /// Subtract integer origins first; no separate effect clock or frame index.
    public func amount(clock: ClipTimeMap, elapsedTimelineTicks: Double) -> Double {
        guard !clock.reversed, let offset = clock.sourceOffset(elapsedTimelineTicks: elapsedTimelineTicks) else { return 0 }
        let relative = Double(clock.sourceStart - sourceStart) + offset
        guard relative.isFinite, relative >= 0, relative < Double(sourceDuration) else { return 0 }
        let strength = Double(intensityPercent) / 100
        switch envelope {
        case .steady: return strength
        case .breathe:
            let p = relative / Double(sourceDuration)
            // Smooth attack/release, 20% each. At the plateau the exact
            // selected strength is preserved; no discontinuous flash.
            let x = min(1, max(0, min(p, 1 - p) / 0.2))
            return strength * x * x * (3 - 2 * x)
        }
    }

    /// Bounded displacement in original cropped source pixels. Scale to
    /// small media without making 4K footage require wider work buffers.
    public static func rgbOffset(shortEdge: Double, amount: Double) -> Double? {
        guard shortEdge.isFinite, shortEdge > 0, amount.isFinite, (0...1).contains(amount) else { return nil }
        return min(24, shortEdge * 0.04) * amount
    }

    private enum CodingKeys: String, CodingKey { case style, intensityPercent, envelope, sourceStart, sourceDuration }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(style: try c.decode(Style.self, forKey: .style),
                               intensityPercent: try c.decode(Int.self, forKey: .intensityPercent),
                               envelope: try c.decode(Envelope.self, forKey: .envelope),
                               sourceStart: try c.decode(Int64.self, forKey: .sourceStart),
                               sourceDuration: try c.decode(Int64.self, forKey: .sourceDuration))
        else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Invalid picture effect anchor or intensity")) }
        self = value
    }
}
