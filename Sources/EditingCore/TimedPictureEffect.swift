// SPDX-License-Identifier: MIT
import Foundation

/// Source-anchored, non-destructive picture effect. A timing envelope is
/// independent of the renderer and survives a clip split or speed edit.
public struct TimedPictureEffect: Codable, Equatable, Sendable {
    public enum Style: String, Codable, CaseIterable, Hashable, Sendable { case cinematicGlow, rgbSplit, cameraShake, cameraMotionBlur, filmGrain, lensVignette, tiltShift }
    public enum Envelope: String, Codable, CaseIterable, Hashable, Sendable { case steady, breathe, custom, keyframes }
    public static let maximumStackCount = 3

    /// A bounded ordered, nonduplicated stack. Camera blur already
    /// includes shake, so applying both would zoom and move twice.
    public static func acceptsStack(_ effects: [Self]) -> Bool {
        guard effects.count <= maximumStackCount else { return false }
        let styles = Set(effects.map(\.style))
        return styles.count == effects.count &&
            !(styles.contains(.cameraShake) && styles.contains(.cameraMotionBlur))
    }

    public static func availableStyles(in effects: [Self]) -> [Style] {
        let used = Set(effects.map(\.style))
        return Style.allCases.filter { style in
            !used.contains(style) &&
            !(style == .cameraShake && used.contains(.cameraMotionBlur)) &&
            !(style == .cameraMotionBlur && used.contains(.cameraShake))
        }
    }

    public static let controlPointCount = 5
    public static let defaultControlPoints = [0, 100, 0, 100, 0]
    /// Fixed source-relative positions: 0%, 25%, 50%, 75%, 100%.
    /// Values are relative to the selected overall strength.
    public let controlPoints: [Int]?
    public let keyframeCurve: EffectKeyframeCurve?
    public let style: Style
    public let intensityPercent: Int
    public let envelope: Envelope
    public let sourceStart: Int64
    public let sourceDuration: Int64

    public init?(style: Style = .cinematicGlow, intensityPercent: Int, envelope: Envelope,
                 sourceStart: Int64, sourceDuration: Int64, controlPoints: [Int]? = nil,
                 keyframeCurve: EffectKeyframeCurve? = nil) {
        guard (1...100).contains(intensityPercent), sourceStart >= 0, sourceDuration > 0,
              !sourceStart.addingReportingOverflow(sourceDuration).overflow else { return nil }
        if envelope == .custom {
            guard let controlPoints, controlPoints.count == Self.controlPointCount,
                  controlPoints.allSatisfy({ (0...100).contains($0) }) else { return nil }
        } else if controlPoints != nil { return nil }
        guard (envelope == .keyframes) == (keyframeCurve != nil) else { return nil }
        self.style = style
        self.intensityPercent = intensityPercent
        self.envelope = envelope
        self.sourceStart = sourceStart
        self.sourceDuration = sourceDuration
        self.controlPoints = controlPoints
        self.keyframeCurve = keyframeCurve
    }
    public var sourceEnd: Int64 { sourceStart + sourceDuration }

    /// Open free-position editing without altering any existing envelope.
    public var editableKeyframes: EffectKeyframeCurve? {
        switch envelope {
        case .steady:
            return EffectKeyframeCurve(points: [.init(position: 0, value: 100), .init(position: 1000, value: 100)])
        case .breathe:
            return EffectKeyframeCurve(points: [.init(position: 0, value: 0), .init(position: 200, value: 100),
                .init(position: 800, value: 100), .init(position: 1000, value: 0)])
        case .custom:
            return controlPoints.flatMap(EffectKeyframeCurve.fixed)
        case .keyframes:
            return keyframeCurve
        }
    }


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
        let amount = Double(intensityPercent) / 100 *
            Self.multiplier(envelope: envelope, progress: relative / Double(sourceDuration), controlPoints: controlPoints, keyframeCurve: keyframeCurve)
        return Sample(amount: amount, sourceSeconds: relative / Double(Project.timescale))
    }

    /// The inspector renders the exact same curve as the compositor.
    /// Smoothstep per segment gives continuously differentiable, bounded
    /// interpolation without spline overshoot; no allocation per sample.
    public static func multiplier(envelope: Envelope, progress: Double, controlPoints: [Int]? = nil,
                                  keyframeCurve: EffectKeyframeCurve? = nil) -> Double {
        guard progress.isFinite, (0...1).contains(progress) else { return 0 }
        func smooth(_ x: Double) -> Double { x * x * (3 - 2 * x) }
        switch envelope {
        case .steady: return 1
        case .breathe:
            return smooth(min(1, max(0, min(progress, 1 - progress) / 0.2)))
        case .keyframes: return keyframeCurve?.multiplier(progress: progress) ?? 0
        case .custom:
            guard let points = controlPoints, points.count == controlPointCount else { return 0 }
            let scaled = progress * Double(controlPointCount - 1)
            let i = min(controlPointCount - 2, Int(scaled))
            let a = points[i], b = points[i + 1]
            guard (0...100).contains(a), (0...100).contains(b) else { return 0 }
            return (Double(a) + Double(b - a) * smooth(scaled - Double(i))) / 100
        }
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

    /// Three deterministic shutter taps across a 180-degree shutter at the
    /// existing 30 fps output grid. Each tap is evaluated through the same
    /// canonical source map; no neighboring media frames or second clock.
    public struct CameraShutter: Equatable, Sendable {
        public let left: ShakePose
        public let center: ShakePose
        public let right: ShakePose
        public let leftTimelineTicks: Double
        public let centerTimelineTicks: Double
        public let rightTimelineTicks: Double
        public var isStatic: Bool { left == center && right == center }
    }

    public func shutter(clock: ClipTimeMap, elapsedTimelineTicks: Double) -> CameraShutter? {
        guard style == .cameraMotionBlur,
              let centerSample = sample(clock: clock, elapsedTimelineTicks: elapsedTimelineTicks),
              centerSample.amount > 0,
              let center = Self.shakePose(seconds: centerSample.sourceSeconds, amount: centerSample.amount)
        else { return nil }
        // 30 fps = 20 project ticks/frame. Half-frame exposure interval
        // places outer taps five ticks from center. A hard cut clamps each
        // tap to this clip's half-open timeline range, never another clip.
        let halfExposure = Double(Project.timescale) / 30 / 4
        let last = max(0, Double(clock.timelineDuration).nextDown)
        let leftTime = max(0, elapsedTimelineTicks - halfExposure)
        let rightTime = min(last, elapsedTimelineTicks + halfExposure)
        func pose(at time: Double) -> ShakePose? {
            guard let tap = sample(clock: clock, elapsedTimelineTicks: time) else {
                return Self.shakePose(seconds: 0, amount: 0)
            }
            return Self.shakePose(seconds: tap.sourceSeconds, amount: tap.amount)
        }
        guard let left = pose(at: leftTime), let right = pose(at: rightTime) else { return nil }
        return CameraShutter(left: left, center: center, right: right,
                             leftTimelineTicks: leftTime, centerTimelineTicks: elapsedTimelineTicks,
                             rightTimelineTicks: rightTime)
    }

    /// One immutable 256² monochrome tile, generated once by the native
    /// renderer. The generator is deterministic, independent of render
    /// order, and uses no system randomness or user media.
    public static let grainTileSide = 256
    public static func grainTileRGBA() -> Data {
        var bytes = Data(count: grainTileSide * grainTileSide * 4)
        var state: UInt32 = 0x9E3779B9
        bytes.withUnsafeMutableBytes { raw in
            let values = raw.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: values.count, by: 4) {
                state ^= state << 13; state ^= state >> 17; state ^= state << 5
                let v = UInt8(52 + (state % 152))
                values[i] = v; values[i+1] = v; values[i+2] = v; values[i+3] = 255
            }
        }
        return bytes
    }

    public struct GrainPhase: Equatable, Sendable {
        public let x: Int
        public let y: Int
        public let scale: Double
    }

    /// Source-time grain at 24 discrete phases/sec. Floor a bounded time
    /// value before converting to an integer, even on very long media.
    /// No giant-coordinate transforms, no per-frame texture regeneration.
    public static func grainPhase(seconds: Double, shortEdge: Double) -> GrainPhase? {
        guard seconds.isFinite, seconds >= 0, shortEdge.isFinite, shortEdge > 0 else { return nil }
        let cycle = Double(grainTileSide) / 24
        let tick = Int((seconds.truncatingRemainder(dividingBy: cycle) * 24).rounded(.down)) % grainTileSide
        return GrainPhase(x: (tick * 73) % grainTileSide, y: (tick * 151) % grainTileSide,
                          scale: min(3, max(1, shortEdge / 720)))
    }

    /// Bounded displacement in original cropped source pixels. Scale to
    /// small media without making 4K footage require wider work buffers.
    public static func rgbOffset(shortEdge: Double, amount: Double) -> Double? {
        guard shortEdge.isFinite, shortEdge > 0, amount.isFinite, (0...1).contains(amount) else { return nil }
        return min(24, shortEdge * 0.04) * amount
    }

    private enum CodingKeys: String, CodingKey { case style, intensityPercent, envelope, sourceStart, sourceDuration, controlPoints, keyframeCurve }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = Self(style: try c.decode(Style.self, forKey: .style),
                               intensityPercent: try c.decode(Int.self, forKey: .intensityPercent),
                               envelope: try c.decode(Envelope.self, forKey: .envelope),
                               sourceStart: try c.decode(Int64.self, forKey: .sourceStart),
                               sourceDuration: try c.decode(Int64.self, forKey: .sourceDuration),
                               controlPoints: try c.decodeIfPresent([Int].self, forKey: .controlPoints),
                               keyframeCurve: try c.decodeIfPresent(EffectKeyframeCurve.self, forKey: .keyframeCurve))
        else { throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath, debugDescription: "Invalid picture effect anchor or intensity")) }
        self = value
    }
}
