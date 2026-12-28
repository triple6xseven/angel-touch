import Foundation

/// A manually chosen clean frame supplies real background pixels for a
/// static-camera shot. No generated fill and no claim of temporal inpainting.
public struct CleanPlate: Codable, Equatable, Sendable {
    public let region: UnitRegion
    public let referenceSourceTick: Int64

    public init?(region: UnitRegion, referenceSourceTick: Int64) {
        guard referenceSourceTick >= 0, region.width >= 0.01, region.height >= 0.01,
              region.width * region.height <= 0.5 else { return nil }
        self.region = region
        self.referenceSourceTick = referenceSourceTick
    }

    private enum CodingKeys: String, CodingKey { case region, referenceSourceTick }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = try Self(region: c.decode(UnitRegion.self, forKey: .region),
                                   referenceSourceTick: c.decode(Int64.self, forKey: .referenceSourceTick))
        else { throw TimelineError.invalidCleanPlate }
        self = value
    }
}

public extension Project {
    mutating func setCleanPlate(clipID: UUID, plate: CleanPlate?) throws {
        try validate()
        guard let index = clips.firstIndex(where: { $0.id == clipID }) else { throw TimelineError.missingClip }
        var candidate = self
        candidate.clips[index].cleanPlate = plate
        try candidate.validate()
        self = candidate
    }
}
