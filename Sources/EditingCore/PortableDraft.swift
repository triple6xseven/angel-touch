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
    public static let sequenceFormatVersion = 2
    public static let magic = Data("ANGELD01".utf8)
    public static let maximumManifestBytes = 8 * 1024 * 1024
    public static let maximumOriginals = 512
    public static let maximumPayloadBytes: UInt64 = 4 * 1024 * 1024 * 1024
    public static let digestBytes: UInt64 = 32
    public let version: Int
    public let title: String
    private let legacyProject: Project?
    public let document: ProjectDocument?
    public var project: Project { document?.activeProject ?? legacyProject! }
    public let originals: [Original]

    public enum Issue: Error, Equatable, Sendable { case invalidManifest, tooLarge, invalidMapping }

    public init(title: String, project: Project, originals: [Original]) throws {
        self.version = Self.formatVersion
        self.title = title
        self.legacyProject = project
        self.document = nil
        self.originals = originals
        try validate()
    }

    public init(title: String, document: ProjectDocument, originals: [Original]) throws {
        self.version = Self.sequenceFormatVersion
        self.title = title; self.legacyProject = nil; self.document = document
        self.originals = originals
        try validate()
    }

    private enum CodingKeys: String, CodingKey { case version, title, project, document, originals }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        title = try c.decode(String.self, forKey: .title)
        originals = try c.decode([Original].self, forKey: .originals)
        switch version {
        case Self.formatVersion:
            guard !c.contains(.document) else { throw Issue.invalidManifest }
            legacyProject = try c.decode(Project.self, forKey: .project); document = nil
        case Self.sequenceFormatVersion:
            guard !c.contains(.project) else { throw Issue.invalidManifest }
            legacyProject = nil; document = try c.decode(ProjectDocument.self, forKey: .document)
        default: throw Issue.invalidManifest
        }
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(title, forKey: .title)
        try c.encode(originals, forKey: .originals)
        if let document { try c.encode(document, forKey: .document) }
        else { try c.encode(project, forKey: .project) }
    }

    /// The order is part of the stream contract. Reject duplicates, omitted
    /// assets, unreferenced archive entries and lengths above the byte budget.
    public func validate() throws {
        guard ((version == Self.formatVersion && legacyProject != nil && document == nil) ||
               (version == Self.sequenceFormatVersion && legacyProject == nil && document != nil)),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 80, title.utf8.count <= 512,
              title.rangeOfCharacter(from: .controlCharacters) == nil,
              title.rangeOfCharacter(from: .newlines) == nil,
              originals.count <= Self.maximumOriginals, originals.count == project.assets.count
        else { throw Issue.invalidManifest }
        if let document { try document.validate() }
        else { try project.validate() }
        guard zip(originals, project.assets).allSatisfy({ $0.0.id == $0.1.id && $0.0.byteCount > 0 })
        else { throw Issue.invalidManifest }
        var total: UInt64 = 0
        for item in originals {
            guard item.byteCount <= Self.maximumPayloadBytes - total else { throw Issue.tooLarge }
            total += item.byteCount
        }
    }

    public func encoded() throws -> Data {
        // Codable.encode(to:) already validates the exact immutable manifest.
        // Keep the byte cap here; don't validate the entire graph twice.
        let bytes = try JSONEncoder().encode(self)
        guard bytes.count <= Self.maximumManifestBytes else { throw Issue.tooLarge }
        return bytes
    }

    public static func decode(_ bytes: Data) throws -> Self {
        guard !bytes.isEmpty, bytes.count <= maximumManifestBytes else { throw Issue.tooLarge }
        // Codable.init(from:) validates before an instance is returned.
        return try JSONDecoder().decode(Self.self, from: bytes)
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
        // The legacy remap API must not silently discard inactive sequences.
        guard document == nil else { throw Issue.invalidMapping }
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
            if let matte=copy.clips[i].subjectMatte {
                guard let fresh=mapping[matte.assetID] else{throw Issue.invalidMapping}
                copy.clips[i].subjectMatte=matte.remapped(fresh)
            }
        }
        try copy.validate()
        return copy
    }

    public func remappingDocument(_ mapping: [UUID: UUID]) throws -> ProjectDocument {
        try validate()
        if let document { return try document.remappingAssets(mapping) }
        return try ProjectDocument(legacy: remappingAssets(mapping))
    }
}
