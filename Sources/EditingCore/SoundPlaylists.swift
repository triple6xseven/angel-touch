// SPDX-License-Identifier: MIT
import Foundation

/// Local, ordered references to existing library sounds. A playlist neither
/// owns media bytes nor changes a sound's record, title, tags or project copies.
public struct SoundPlaylists: Equatable, Sendable {
    public struct Playlist: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public fileprivate(set) var name: String
        public fileprivate(set) var members: [UUID]
    }

    private struct Wire: Codable {
        let version: Int
        let playlists: [Playlist]
    }

    public static let maximumPlaylists = 64
    public static let maximumMemberships = 4_096
    public static let maximumRecordBytes = 256 * 1_024
    public private(set) var playlists: [Playlist] = []

    public init() {}

    public init(encoded data: Data) throws {
        guard !data.isEmpty, data.count <= Self.maximumRecordBytes else { throw SoundShelf.Issue.corrupt }
        do {
            let wire = try JSONDecoder().decode(Wire.self, from: data)
            guard wire.version == 1 else { throw SoundShelf.Issue.corrupt }
            playlists = wire.playlists
            try validate()
            guard try encoded() == data else { throw SoundShelf.Issue.corrupt }
        } catch { throw SoundShelf.Issue.corrupt }
    }

    public subscript(_ id: UUID) -> Playlist? { playlists.first { $0.id == id } }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(Wire(version: 1, playlists: playlists))
        guard bytes.count <= Self.maximumRecordBytes else { throw SoundShelf.Issue.full }
        return bytes
    }

    @discardableResult
    public mutating func create(name: String, id: UUID = UUID(), members: [UUID] = []) throws -> UUID {
        let title = try SoundShelf.title(name)
        guard self[id] == nil else { throw SoundShelf.Issue.stale }
        guard !playlists.contains(where: { Self.key($0.name) == Self.key(title) }) else { throw SoundShelf.Issue.duplicate }
        var copy = self
        copy.playlists.append(Playlist(id: id, name: title, members: members))
        _ = try copy.encoded()
        self = copy
        return id
    }

    public mutating func rename(_ id: UUID, to name: String) throws {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { throw SoundShelf.Issue.stale }
        let title = try SoundShelf.title(name)
        guard !playlists.contains(where: { $0.id != id && Self.key($0.name) == Self.key(title) }) else {
            throw SoundShelf.Issue.duplicate
        }
        var copy = self
        copy.playlists[i].name = title
        _ = try copy.encoded()
        self = copy
    }

    public mutating func delete(_ id: UUID) throws {
        guard let i = playlists.firstIndex(where: { $0.id == id }) else { throw SoundShelf.Issue.stale }
        playlists.remove(at: i)
    }

    public mutating func setMembership(_ sound: UUID, in playlist: UUID, included: Bool) throws {
        guard let i = playlists.firstIndex(where: { $0.id == playlist }) else { throw SoundShelf.Issue.stale }
        var copy = self
        if included {
            guard !copy.playlists[i].members.contains(sound) else { return }
            copy.playlists[i].members.append(sound)
        } else {
            copy.playlists[i].members.removeAll { $0 == sound }
        }
        _ = try copy.encoded()
        self = copy
    }

    @discardableResult
    public mutating func appendMembers(_ ids:[UUID],in playlist:UUID,expectedMembers:[UUID])throws->Int {
        guard let i=playlists.firstIndex(where:{$0.id==playlist}),playlists[i].members==expectedMembers,
              !ids.isEmpty,ids.count<=SoundShelf.maximumItems,Set(ids).count==ids.count else { throw SoundShelf.Issue.stale }
        let existing=Set(expectedMembers)
        let additions=ids.filter { !existing.contains($0) }
        guard !additions.isEmpty else { return 0 }
        var next=self
        next.playlists[i].members.append(contentsOf:additions)
        _=try next.encoded()
        self=next
        return additions.count
    }

    public mutating func move(in playlist: UUID, from offsets: IndexSet, to destination: Int) throws {
        guard let i = playlists.firstIndex(where: { $0.id == playlist }) else { throw SoundShelf.Issue.stale }
        let prior = playlists[i].members
        guard !offsets.isEmpty, offsets.allSatisfy({ prior.indices.contains($0) }),
              (0...prior.count).contains(destination) else { throw SoundShelf.Issue.stale }
        let moving = offsets.map { prior[$0] }
        var remaining = prior.enumerated().filter { !offsets.contains($0.offset) }.map(\.element)
        let insert = destination - offsets.filter { $0 < destination }.count
        remaining.insert(contentsOf: moving, at: insert)
        playlists[i].members = remaining
    }

    /// Missing originals are omitted from playback and remain explicit
    /// references in the organizer until the person removes them.
    public func ordered(_ items: [SoundShelf.Item], in playlist: UUID) -> [SoundShelf.Item] {
        guard let list = self[playlist] else { return [] }
        let lookup = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return list.members.compactMap { lookup[$0] }
    }

    private func validate() throws {
        guard playlists.count <= Self.maximumPlaylists else { throw SoundShelf.Issue.full }
        var ids = Set<UUID>()
        var names = Set<String>()
        var total = 0
        for list in playlists {
            guard ids.insert(list.id).inserted, names.insert(Self.key(list.name)).inserted,
                  try SoundShelf.title(list.name) == list.name,
                  Set(list.members).count == list.members.count else { throw SoundShelf.Issue.corrupt }
            guard list.members.count <= SoundShelf.maximumItems,
                  list.members.count <= Self.maximumMemberships - total else { throw SoundShelf.Issue.full }
            total += list.members.count
        }
    }

    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
    }
}
