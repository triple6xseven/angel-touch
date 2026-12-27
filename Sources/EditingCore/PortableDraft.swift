import Foundation

/// A self-contained, uncompressed draft envelope. The streaming file adapter
/// authenticates the manifest and each original with SHA-256; it never
/// follows archive-supplied paths. This schema is separate from Project v1-v4.
public struct PortableDraftManifest: Codable, Equatable, Sendable {
    public struct Original: Codable, Equatable, Sendable {
        public let id: UUID
        public let byteCount: UInt64
        public init(id: UUID, byteCount: UInt64) { self.id = id; self.byteCount = byteCount }
    }
    public static let formatVersion = 1
    public static let magic = Data("ANGELD01".utf8)
    public static let maximumManifestBytes = 8 * 1024 * 1024
    public static let maximumOriginals = 512
    public static let maximumPayloadBytes: UInt64 = 4 * 1024 * 1024 * 1024
    public static let digestBytes: UInt64 = 32
    public let version: Int
    public let title: String
    public let project: Project
    public let originals: [Original]

    public enum Issue: Error, Equatable, Sendable { case invalidManifest, tooLarge, invalidMapping }

    public init(title: String, project: Project, originals: [Original]) throws {
        self.version = Self.formatVersion
        self.title = title
        self.project = project
        self.originals = originals
        try validate()
    }

    /// The order is part of the stream contract. Reject duplicates, omitted
    /// assets, unreferenced archive entries and lengths above the byte budget.
    public func validate() throws {
        guard version == Self.formatVersion, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 80, title.utf8.count <= 512,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              title.rangeOfCharacter(from: .newlines) == nil,
              originals.count <= Self.maximumOriginals, originals.count == project.assets.count
        else { throw Issue.invalidManifest }
        try project.validate()
        guard zip(originals, project.assets).allSatisfy({ $0.0.id == $0.1.id && $0.0.byteCount > 0 })
        else { throw Issue.invalidManifest }
        var total: UInt64 = 0
        for item in originals {
            guard item.byteCount <= Self.maximumPayloadBytes - total else { throw Issue.tooLarge }
            total += item.byteCount
        }
    }

    public func encoded() throws -> Data {
        try validate()
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= Self.maximumManifestBytes else { throw Issue.tooLarge }
        return bytes
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard !bytes.isEmpty, bytes.count <= maximumManifestBytes else { throw Issue.tooLarge }
        let manifest = try JSONDecoder().decode(Self.self, from: bytes)
        try manifest.validate()
        return manifest
    }

    /// Header, bounded manifest and digest, followed by each original and
    /// its own digest. Caller checks the exact file length and EOF.
    public func archiveByteCount(manifestBytes: Int) throws -> UInt64 {
        try validate()
        guard manifestBytes > 0, manifestBytes <= Self.maximumManifestBytes else { throw Issue.tooLarge }
        return UInt64(Self.magic.count + 4 + manifestBytes) + Self.digestBytes +
            originals.reduce(UInt64(0)) { $0 + $1.byteCount + Self.digestBytes }
    }

    /// A restored draft must refer to new independently owned media IDs.
    /// Keep every other project field, including captions, transitions,
    /// effects, source ranges, lane positions and exact virtual still clocks.
    public func remappingAssets(_ mapping: [UUID: UUID]) throws -> Project {
        try validate()
        let old = Set(project.assets.map(\.id))
        guard Set(mapping.keys) == old, Set(mapping.values).count == old.count,
              old.isDisjoint(with: mapping.values)
        else { throw Issue.invalidMapping }
        var copy = project
        for i in copy.assets.indices {
            guard let id = mapping[copy.assets[i].id] else { throw Issue.invalidMapping }
            copy.assets[i].id = id
        }
        for i in copy.clips.indices {
            guard let id = mapping[copy.clips[i].assetID] else { throw Issue.invalidMapping }
            copy.clips[i].assetID = id
        }
        try copy.validate()
        return copy
    }
}
