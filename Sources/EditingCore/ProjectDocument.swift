import Foundation

public enum SequenceDocumentError: Error, Equatable, Sendable {
    case unsupportedVersion, invalidTitle, capacity, missingSequence
    case duplicateSequence, duplicateClip, lastSequence, staleSequence, assetIdentityChanged
}

/// One named edit sequence. The shared asset catalog belongs to the project
/// document, never to an individual sequence or a duplicated media file.
public struct TimelineSequence: Identifiable, Equatable, Sendable {
    public let id: UUID
    public private(set) var title: String
    public private(set) var clips: [Clip]
    public private(set) var canvasWidth: Int
    public private(set) var canvasHeight: Int
    public private(set) var transitions: [ClipTransition]

    fileprivate init(id: UUID, title: String, snapshot: Project) {
        self.id = id; self.title = title; self.clips = snapshot.clips
        self.canvasWidth = snapshot.canvasWidth; self.canvasHeight = snapshot.canvasHeight
        self.transitions = snapshot.transitions
    }

    fileprivate func snapshot(assets: [MediaAsset]) -> Project {
        Project(assets: assets, clips: clips, canvasWidth: canvasWidth, canvasHeight: canvasHeight,
                transitions: transitions)
    }

    fileprivate mutating func rename(_ title: String) { self.title = title }
}

/// New versioned document envelope, distinct from the existing flat Project
/// snapshot. Legacy format versions 1...10 still decode through Project.
/// Reading never edits a legacy file; the storage owner decides when to write.
public struct ProjectDocument: Codable, Equatable, Sendable {
    public static let documentVersion = 1
    public static let maximumSequences = 32
    public static let maximumAssets = 4_096
    public static let maximumClips = 32_768
    /// Stable inside each document; a real workspace ID scopes it across files.
    public static let legacySequenceID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public private(set) var assets: [MediaAsset]
    public private(set) var sequences: [TimelineSequence]
    public private(set) var activeSequenceID: UUID

    public init(legacy: Project, title: String = "Sequence 1") throws {
        assets = legacy.assets
        activeSequenceID = Self.legacySequenceID
        sequences = [TimelineSequence(id: activeSequenceID, title: try Self.validTitle(title), snapshot: legacy)]
        try validate()
    }

    public var activeProject: Project {
        // Every public mutation and decoder validates the active identity.
        sequences.first(where: { $0.id == activeSequenceID })!.snapshot(assets: assets)
    }

    public func project(sequenceID: UUID) throws -> Project {
        guard let sequence = sequences.first(where: { $0.id == sequenceID }) else { throw SequenceDocumentError.missingSequence }
        return sequence.snapshot(assets: assets)
    }

    private static func validTitle(_ title: String) throws -> String {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256, !value.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }) else { throw SequenceDocumentError.invalidTitle }
        return value
    }

    public func validate() throws {
        var catalog = Project.CatalogValidation(assets: assets)
        try validate(reusing: &catalog)
    }

    private func validate(reusing catalog: inout Project.CatalogValidation) throws {
        guard !sequences.isEmpty, sequences.count <= Self.maximumSequences,
              assets.count <= Self.maximumAssets else { throw SequenceDocumentError.capacity }
        var sequenceIDs = Set<UUID>(), clipIDs = Set<UUID>()
        for sequence in sequences {
            guard sequenceIDs.insert(sequence.id).inserted else { throw SequenceDocumentError.duplicateSequence }
            guard try Self.validTitle(sequence.title) == sequence.title else { throw SequenceDocumentError.invalidTitle }
            guard sequence.clips.count <= Self.maximumClips - clipIDs.count else { throw SequenceDocumentError.capacity }
            for clip in sequence.clips {
                guard clipIDs.insert(clip.id).inserted else { throw SequenceDocumentError.duplicateClip }
            }
            try catalog.validateTimeline(clips: sequence.clips, canvasWidth: sequence.canvasWidth,
                                         canvasHeight: sequence.canvasHeight, transitions: sequence.transitions)
        }
        guard sequenceIDs.contains(activeSequenceID) else { throw SequenceDocumentError.missingSequence }
    }

    public mutating func select(_ id: UUID) throws {
        guard sequences.contains(where: { $0.id == id }) else { throw SequenceDocumentError.missingSequence }
        activeSequenceID = id
    }

    @discardableResult
    public mutating func create(title: String, canvasWidth: Int, canvasHeight: Int, id: UUID = UUID()) throws -> UUID {
        var next = self
        next.sequences.append(.init(id: id, title: try Self.validTitle(title),
                                    snapshot: Project(canvasWidth: canvasWidth, canvasHeight: canvasHeight)))
        next.activeSequenceID = id
        try next.validate(); self = next
        return id
    }

    public mutating func rename(_ id: UUID, title: String) throws {
        guard let i = sequences.firstIndex(where: { $0.id == id }) else { throw SequenceDocumentError.missingSequence }
        let title = try Self.validTitle(title)
        sequences[i].rename(title)
    }

    @discardableResult
    public mutating func duplicate(_ id: UUID, title: String, newID: UUID = UUID()) throws -> UUID {
        let source = try project(sequenceID: id)
        var snapshot = source
        var ids: [UUID: UUID] = [:]
        for i in snapshot.clips.indices {
            let previous = snapshot.clips[i].id
            let fresh = UUID()
            ids[previous] = fresh
            snapshot.clips[i].id = fresh
        }
        snapshot.transitions = try source.transitions.map { transition in
            guard let from = ids[transition.fromClipID], let to = ids[transition.toClipID] else {
                throw TimelineError.invalidTransition
            }
            return ClipTransition(fromClipID: from, toClipID: to, durationTicks: transition.durationTicks, style: transition.style)
        }
        var next = self
        next.sequences.append(.init(id: newID, title: try Self.validTitle(title), snapshot: snapshot))
        next.activeSequenceID = newID
        try next.validate(); self = next
        return newID
    }

    public mutating func remove(_ id: UUID) throws {
        guard sequences.count > 1 else { throw SequenceDocumentError.lastSequence }
        guard let i = sequences.firstIndex(where: { $0.id == id }) else { throw SequenceDocumentError.missingSequence }
        var next = self
        next.sequences.remove(at: i)
        if next.activeSequenceID == id { next.activeSequenceID = next.sequences[min(i, next.sequences.count - 1)].id }
        // Removing a sequence is not authorization to remove shared originals.
        try next.validate(); self = next
    }

    /// Commit only the named, currently active edit. Retain all shared sources,
    /// merge newly imported references exactly once, and refuse a replacement
    /// of an existing asset identity under a reused UUID.
    public mutating func commitActive(_ snapshot: Project, expectedSequenceID: UUID) throws {
        guard activeSequenceID == expectedSequenceID,
              let i = sequences.firstIndex(where: { $0.id == activeSequenceID }) else {
            throw SequenceDocumentError.staleSequence
        }
        try snapshot.validate()
        var next = self
        var byID = Dictionary(uniqueKeysWithValues: next.assets.enumerated().map { ($0.element.id, $0.offset) })
        for source in snapshot.assets {
            if let position = byID[source.id] {
                let prior = next.assets[position]
                guard prior.kind == source.kind, prior.filename == source.filename,
                      prior.durationTicks == source.durationTicks ||
                        (source.kind == .image && source.durationTicks >= prior.durationTicks) else {
                    throw SequenceDocumentError.assetIdentityChanged
                }
                next.assets[position] = source
            } else {
                byID[source.id] = next.assets.count
                next.assets.append(source)
            }
        }
        next.sequences[i] = .init(id: expectedSequenceID, title: sequences[i].title, snapshot: snapshot)
        try next.validate(); self = next
    }

    /// Portable backup restore remaps every source reference in every
    /// sequence together. Clip/sequence IDs stay scoped to the new draft.
    public func remappingAssets(_ mapping: [UUID: UUID]) throws -> ProjectDocument {
        try validate()
        let old = Set(assets.map(\.id))
        guard Set(mapping.keys) == old, Set(mapping.values).count == old.count,
              old.isDisjoint(with: mapping.values) else { throw SequenceDocumentError.assetIdentityChanged }
        var catalog = assets
        for i in catalog.indices {
            guard let fresh = mapping[catalog[i].id] else { throw SequenceDocumentError.assetIdentityChanged }
            catalog[i].id = fresh
        }
        let timelines = try sequences.map { sequence in
            var snapshot = sequence.snapshot(assets: catalog)
            for i in snapshot.clips.indices {
                guard let fresh = mapping[snapshot.clips[i].assetID] else { throw SequenceDocumentError.assetIdentityChanged }
                snapshot.clips[i].assetID = fresh
                if let matte=snapshot.clips[i].subjectMatte {
                    guard let freshMatte=mapping[matte.assetID] else{throw SequenceDocumentError.assetIdentityChanged}
                    snapshot.clips[i].subjectMatte=matte.remapped(freshMatte)
                }
            }
            return TimelineSequence(id: sequence.id, title: sequence.title, snapshot: snapshot)
        }
        let copy = ProjectDocument(catalog: catalog, sequences: timelines, active: activeSequenceID)
        try copy.validate()
        return copy
    }

    private enum CodingKeys: String, CodingKey { case documentVersion, assets, sequences, activeSequenceID }
    private enum SequenceKeys: String, CodingKey { case id, title, timeline }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.documentVersion) else {
            // A malformed envelope must not silently fall back to flat format.
            guard !c.contains(.sequences), !c.contains(.activeSequenceID) else { throw SequenceDocumentError.unsupportedVersion }
            try self.init(legacy: Project(from: decoder))
            return
        }
        guard try c.decode(Int.self, forKey: .documentVersion) == Self.documentVersion else {
            throw SequenceDocumentError.unsupportedVersion
        }
        var media = try c.nestedUnkeyedContainer(forKey: .assets)
        if let count = media.count, count > Self.maximumAssets { throw SequenceDocumentError.capacity }
        var catalog: [MediaAsset] = []
        while !media.isAtEnd {
            guard catalog.count < Self.maximumAssets else { throw SequenceDocumentError.capacity }
            catalog.append(try media.decode(MediaAsset.self))
        }
        // The catalog is validated lazily after each timeline's format and
        // canvas checks, preserving which malformed field is reported first.
        var validation: Project.CatalogValidation? = .init(assets: catalog)
        var records = try c.nestedUnkeyedContainer(forKey: .sequences)
        if let count = records.count, count > Self.maximumSequences { throw SequenceDocumentError.capacity }
        var timelines: [TimelineSequence] = [], clipCount = 0
        while !records.isAtEnd {
            guard timelines.count < Self.maximumSequences else { throw SequenceDocumentError.capacity }
            let record = try records.nestedContainer(keyedBy: SequenceKeys.self)
            let id = try record.decode(UUID.self, forKey: .id)
            let title = try record.decode(String.self, forKey: .title)
            let timeline = try Project(from: record.superDecoder(forKey: .timeline), sharedCatalog: &validation)
            guard timeline.clips.count <= Self.maximumClips - clipCount else { throw SequenceDocumentError.capacity }
            clipCount += timeline.clips.count
            timelines.append(.init(id: id, title: title, snapshot: timeline))
        }
        self.init(catalog: catalog, sequences: timelines, active: try c.decode(UUID.self, forKey: .activeSequenceID))
        // Recheck all document-wide identities and every sequence, but do
        // not scan the already-validated shared caption catalog again.
        if var checked = validation {
            try validate(reusing: &checked)
        } else {
            try validate()
        }
    }

    private init(catalog: [MediaAsset], sequences: [TimelineSequence], active: UUID) {
        assets = catalog; self.sequences = sequences; activeSequenceID = active
    }

    public func encode(to encoder: Encoder) throws {
        var catalog = Project.CatalogValidation(assets: assets)
        try validate(reusing: &catalog)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.documentVersion, forKey: .documentVersion)
        try c.encode(assets, forKey: .assets)
        try c.encode(activeSequenceID, forKey: .activeSequenceID)
        var list = c.nestedUnkeyedContainer(forKey: .sequences)
        for sequence in sequences {
            var record = list.nestedContainer(keyedBy: SequenceKeys.self)
            try record.encode(sequence.id, forKey: .id)
            try record.encode(sequence.title, forKey: .title)
            try catalog.encodeTimeline(to: record.superEncoder(forKey: .timeline), clips: sequence.clips,
                                       canvasWidth: sequence.canvasWidth, canvasHeight: sequence.canvasHeight,
                                       transitions: sequence.transitions)
        }
    }
}


public extension Project {
    /// Add another instance of an immutable original already in the media bin;
    /// no file copy or duplicate asset ID. Existing lane placement is stable.
    @discardableResult
    mutating func appendExistingAsset(_ id: UUID, clipID: UUID = UUID()) throws -> UUID {
        try validate()
        guard let source = assets.first(where: { $0.id == id }) else { throw TimelineError.missingAsset }
        guard !clips.contains(where: { $0.id == clipID }) else { throw TimelineError.duplicateClipID }
        let track = source.kind == .audio ? 1 : 0
        let start = clips.filter { $0.track == track }.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
        let duration = source.kind == .image ? min(source.durationTicks, Int64(Self.timescale) * 3) : source.durationTicks
        var next = self
        next.clips.append(Clip(id: clipID, assetID: source.id, sourceDurationTicks: duration,
                               timelineStartTicks: start, track: track))
        try next.validate(); self = next
        return clipID
    }
}
