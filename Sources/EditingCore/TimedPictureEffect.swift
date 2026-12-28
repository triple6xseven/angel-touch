// SPDX-License-Identifier: MIT
import Foundation

/// Source-anchored, non-destructive picture effect. A timing envelope is
/// independent of the renderer and survives a clip split or speed edit.
public struct TimedPictureEffect: Codable, Equatable, Sendable {
    public enum Style: String, Codable, CaseIterable, Hashable, Sendable { case cinematicGlow, rgbSplit, cameraShake }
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
    public struct Sample: Equatable, Sendable {
        public let amount: Double
        public let sourceSeconds: Double
    }

    public func sample(clock: ClipTimeMap, elapsedTimelineTicks: Double) -> Sample? {
        guard !clock.reversed, let offset = clock.sourceOffset(elapsedTimelineTicks: elapsedTimelineTicks) else { return nil }
        let relative = Double(clock.sourceStart - sourceStart) + offset
        guard relative.isFinite, relative >= 0, relative < Double(sourceDuration) else { return nil }
        let strength = Double(intensityPercent) / 100
        let amount: Double
        switch envelope {
        case .steady: amount = strength
        case .breathe:
            let p = relative / Double(sourceDuration)
            // Smooth attack/release, 20% each. At the plateau the exact
            // selected strength is preserved; no discontinuous flash.
            let x = min(1, max(0, min(p, 1 - p) / 0.2))
            amount = strength * x * x * (3 - 2 * x)
        }
        return Sample(amount: amount, sourceSeconds: relative / Double(Project.timescale))
    }

    public func amount(clock: ClipTimeMap, elapsedTimelineTicks: Double) -> Double {
        sample(clock: clock, elapsedTimelineTicks: elapsedTimelineTicks)?.amount ?? 0
    }

    public struct ShakePose: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let zoom: Double
        // Zoom is about the crop center and translation is a fraction of
        // the crop dimensions. This is the exact no-uncovered-edge condition.
        public var coversCrop: Bool {
            zoom >= 1 && (zoom - 1) / 2 + 1e-12 >= max(abs(x), abs(y))
        }
    }

    /// Deterministic band-limited source-time shake. No random state, frame
    /// accumulation or device refresh rate. Integer-origin source mapping is
    /// shared by preview, export, trim/split and velocity.
    public static func shakePose(seconds: Double, amount: Double) -> ShakePose? {
        guard seconds.isFinite, seconds >= 0, amount.isFinite, (0...1).contains(amount) else { return nil }
        guard amount > 0 else { return ShakePose(x: 0, y: 0, zoom: 1) }
        func wave(_ frequency: Double, _ phase: Double = 0) -> Double {
            // Keep arguments bounded even for long source recordings.
            let period = 1 / frequency
            let local = seconds.truncatingRemainder(dividingBy: period)
            return sin(2 * .pi * local * frequency + phase)
        }
        let x = 0.03 * amount * (0.66 * wave(4.2) + 0.34 * wave(7.7, 0.45))
        let y = 0.024 * amount * (0.65 * wave(3.1, 1.1) + 0.35 * wave(8.6))
        // Constant zoom for a constant strength; avoids a pulsing field of
        // view merely to follow the instantaneous displacement.
        let pose = ShakePose(x: x, y: y, zoom: 1 + 0.066 * amount)
        return pose.coversCrop ? pose : nil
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
