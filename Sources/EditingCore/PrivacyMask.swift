import Foundation

/// A non-destructive raw-source region. Preview/export apply the same mask
/// before the picture's crop, orientation, motion and placement. A tracked
/// path uses absolute source ticks and cannot silently extend past coverage.
public struct PrivacyMask: Codable, Equatable, Sendable {
    public enum Style: String, Codable, CaseIterable, Sendable { case blur, pixelate, cover }
    public struct Sample: Codable, Equatable, Sendable {
        public let tick: Int64
        public let region: UnitRegion
        public init(tick: Int64, region: UnitRegion) { self.tick = tick; self.region = region }
    }

    // Both directions can each round up one endpoint. Keep a strict
    // bounded decode budget without reducing the original sampling cadence.
    public static let maximumSamples = Int(PrivacyTrackingPlan.maximumDuration / PrivacyTrackingPlan.step) + 3
    /// Older builds fail closed when decoding paths above this count.
    public static let legacyMaximumSamples = 302
    public static let maximumGapTicks: Int64 = 120
    public let style: Style
    public let region: UnitRegion
    public let samples: [Sample]

    public init?(style: Style, region: UnitRegion, samples: [Sample] = []) {
        guard Self.validRegion(region), samples.count <= Self.maximumSamples else { return nil }
        if !samples.isEmpty {
            guard samples.count >= 2, let first = samples.first, first.tick >= 0,
                  samples.allSatisfy({ Self.validRegion($0.region) }),
                  zip(samples, samples.dropFirst()).allSatisfy({ pair in
                      pair.1.tick > pair.0.tick && pair.1.tick - pair.0.tick <= Self.maximumGapTicks
                  }) else { return nil }
        }
        self.style = style; self.region = region; self.samples = samples
    }

    // Only style changes; this immutable path was validated at admission.
    // Avoid revalidating thousands of samples for every preview update.
    public func restyled(_ newStyle: Style) -> Self {
        Self(validatedRegion: region, samples: samples, style: newStyle)
    }

    private init(validatedRegion: UnitRegion, samples: [Sample], style: Style) {
        self.region = validatedRegion; self.samples = samples; self.style = style
    }

    private enum CodingKeys: String, CodingKey { case style, region, samples }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let style = try c.decode(Style.self, forKey: .style)
        let region = try c.decode(UnitRegion.self, forKey: .region)
        var list = try c.nestedUnkeyedContainer(forKey: .samples)
        if let n = list.count, n > Self.maximumSamples { throw TimelineError.invalidPrivacyMask }
        var values: [Sample] = []
        while !list.isAtEnd {
            guard values.count < Self.maximumSamples else { throw TimelineError.invalidPrivacyMask }
            values.append(try list.decode(Sample.self))
        }
        guard let valid = Self(style: style, region: region, samples: values) else { throw TimelineError.invalidPrivacyMask }
        self = valid
    }
    private static func validRegion(_ r: UnitRegion) -> Bool {
        r.width >= 0.01 && r.height >= 0.01
    }

    public var isTracked: Bool { !samples.isEmpty }
    public var exceedsLegacySampleLimit: Bool { samples.count > Self.legacyMaximumSamples }

    public func covers(start: Int64, end: Int64, assetEnd: Int64) -> Bool {
        guard start >= 0, end > start, end <= assetEnd else { return false }
        guard let first = samples.first, let last = samples.last else { return true }
        return first.tick <= start && last.tick >= end && last.tick <= assetEnd
    }

    /// Cover the union of neighboring observations, not a narrow interpolated
    /// box that could expose either sampled endpoint between observations.
    /// This is deliberately conservative, but not a guarantee of anonymity.
    public func region(at tick: Double) -> UnitRegion? {
        guard tick.isFinite else { return nil }
        guard let first = samples.first, let last = samples.last else { return region }
        if tick <= Double(first.tick) { return first.region }
        if tick >= Double(last.tick) { return last.region }
        var lo = 1, hi = samples.count - 1
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if Double(samples[mid].tick) < tick { lo = mid + 1 } else { hi = mid }
        }
        let a = samples[lo - 1].region, b = samples[lo].region
        let x = min(a.x, b.x), y = min(a.y, b.y)
        let right = min(1, max(a.x + a.width, b.x + b.width))
        let bottom = min(1, max(a.y + a.height, b.y + b.height))
        return UnitRegion(x: x, y: y, width: min(right - x, 1 - x), height: min(bottom - y, 1 - y))
    }
}

public extension Project {
    mutating func setPrivacyMask(clipID: UUID, mask: PrivacyMask?) throws {
        try validate()
        guard let i = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        var candidate = self
        candidate.clips[i].privacyMask = mask
        try candidate.validate()
        self = candidate
    }
}
