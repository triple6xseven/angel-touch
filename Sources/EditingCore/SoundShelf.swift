// SPDX-License-Identifier: MIT
import Foundation

/// A snapshot of private, reusable audio copies. Projects import their own
/// originals and never depend on an entry here remaining available.
public struct SoundShelf: Sendable {
    public static let maximumFileBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    public static let maximumBytes: Int64 = 8 * 1_024 * 1_024 * 1_024
    public static let maximumItems = 2_048
    public static let maximumTitleLength = 80
    public static let maximumTags = 12
    public static let maximumTagLength = 24
    public static let maximumRecordBytes = 16_384

    public enum Issue: Error, Equatable, Sendable {
        case invalidTitle, invalidTags, unsupported, duplicate, tooLarge, full
        case stale, corrupt, unavailable, writeFailed, busy
    }

    /// The display title never becomes a path. A revision detects an old
    /// sheet even if another window changes the title and then changes it back.
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let title: String
        public let favorite: Bool
        public let tags: [String]
        public let duration: Double
        public let bytes: Int64
        public let added: Date
        public let digest: Data
        public let revision: UUID
        private let suffix: String
        public var filename: String { id.uuidString + "." + suffix }

        public init(id: UUID, title: String, duration: Double, bytes: Int64,
                    fileExtension: String, digest: Data, added: Date = Date()) throws {
            try self.init(id: id, title: title, duration: duration, bytes: bytes, added: added,
                          suffix: fileExtension, digest: digest, favorite: false, tags: [], revision: UUID())
        }

        private init(id: UUID, title: String, duration: Double, bytes: Int64, added: Date,
                     suffix: String, digest: Data, favorite: Bool, tags: [String], revision: UUID) throws {
            guard bytes <= SoundShelf.maximumFileBytes else { throw Issue.tooLarge }
            guard bytes > 0, duration.isFinite, duration > 0, duration <= 7 * 86_400,
                  added.timeIntervalSinceReferenceDate.isFinite,
                  added >= Date.distantPast, added <= Date.distantFuture,
                  digest.count == 32 else { throw Issue.unsupported }
            self.id = id
            self.title = try SoundShelf.title(title)
            self.favorite = favorite
            self.tags = try SoundShelf.tags(tags)
            self.duration = duration
            self.bytes = bytes
            self.added = added
            self.suffix = try SoundShelf.fileExtension(suffix)
            self.digest = digest
            self.revision = revision
        }

        public func editing(title: String, tags: [String], favorite: Bool) throws -> Self {
            let name = try SoundShelf.title(title)
            let labels = try SoundShelf.tags(tags)
            if name == self.title, labels == self.tags, favorite == self.favorite { return self }
            return try Self(id: id, title: name, duration: duration, bytes: bytes, added: added,
                            suffix: suffix, digest: digest, favorite: favorite, tags: labels, revision: UUID())
        }

        private struct Record: Codable {
            let version: Int
            let id: UUID
            let revision: UUID
            let title: String
            let favorite: Bool
            let tags: [String]
            let durationBits: UInt64
            let bytes: Int64
            let dateBits: UInt64
            let suffix: String
            let digest: Data
        }

        /// Store binary64 values as exact integer bit patterns so a restart
        /// doesn't make a valid sheet appear stale due to decimal rounding.
        public func encoded() throws -> Data {
            let record = Record(version: 1, id: id, revision: revision, title: title, favorite: favorite,
                                tags: tags, durationBits: duration.bitPattern, bytes: bytes,
                                dateBits: added.timeIntervalSinceReferenceDate.bitPattern, suffix: suffix,
                                digest: digest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(record)
            guard data.count <= SoundShelf.maximumRecordBytes else { throw Issue.corrupt }
            return data
        }

        public init(encoded data: Data) throws {
            guard !data.isEmpty, data.count <= SoundShelf.maximumRecordBytes else { throw Issue.corrupt }
            do {
                let wire = try JSONDecoder().decode(Record.self, from: data)
                guard wire.version == 1 else { throw Issue.corrupt }
                try self.init(id: wire.id, title: wire.title, duration: Double(bitPattern: wire.durationBits),
                              bytes: wire.bytes, added: Date(timeIntervalSinceReferenceDate: Double(bitPattern: wire.dateBits)),
                              suffix: wire.suffix, digest: wire.digest, favorite: wire.favorite,
                              tags: wire.tags, revision: wire.revision)
                // Reject unknown keys, duplicate fields and noncanonical names.
                guard try encoded() == data else { throw Issue.corrupt }
            } catch { throw Issue.corrupt }
        }
    }

    public let items: [Item]
    public let bytes: Int64

    public init(_ entries: [Item] = []) throws {
        guard entries.count <= Self.maximumItems else { throw Issue.corrupt }
        var ids = Set<UUID>()
        var digests = Set<Data>()
        var sum: Int64 = 0
        for item in entries {
            guard ids.insert(item.id).inserted, digests.insert(item.digest).inserted,
                  item.bytes <= Self.maximumBytes - sum else { throw Issue.corrupt }
            sum += item.bytes
        }
        bytes = sum
        items = entries.sorted {
            if $0.added != $1.added { return $0.added > $1.added }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    public func checkAdding(_ item: Item) throws {
        guard !items.contains(where: { $0.id == item.id }) else { throw Issue.stale }
        guard !items.contains(where: { $0.digest == item.digest }) else { throw Issue.duplicate }
        guard items.count < Self.maximumItems, item.bytes <= Self.maximumBytes - bytes else { throw Issue.full }
    }

    public static func fileExtension(_ value: String) throws -> String {
        guard (1...5).contains(value.utf8.count) else { throw Issue.unsupported }
        let name = value.lowercased()
        switch name {
        case "m4a", "wav", "wave", "mp3", "aac", "caf", "aiff", "aif", "aifc", "flac",
             "mp4", "mov", "m4r", "alac", "ac3", "eac3", "au", "snd":
            return name
        default: throw Issue.unsupported
        }
    }

    public static func title(_ text: String) throws -> String {
        guard let value = clean(text, maximum: maximumTitleLength, bytes: 1_024) else { throw Issue.invalidTitle }
        return value
    }

    public static func tags(_ source: [String]) throws -> [String] {
        guard source.count <= maximumTags else { throw Issue.invalidTags }
        var seen = Set<String>()
        var tags: [String] = []
        for raw in source {
            guard let tag = clean(raw, maximum: maximumTagLength, bytes: 256), !tag.contains(",") else {
                throw Issue.invalidTags
            }
            let key = tag.folding(options: [.caseInsensitive, .widthInsensitive],
                                  locale: Locale(identifier: "en_US_POSIX"))
            if seen.insert(key).inserted { tags.append(tag) }
        }
        return tags
    }

    private static func clean(_ raw: String, maximum: Int, bytes: Int) -> String? {
        guard raw.utf8.count <= bytes * 2 else { return nil }
        // Foundation's whitespace set can consume a boundary U+200B. Reject
        // invisible directional controls before trimming on every platform.
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200B, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return nil
            default: break
            }
        }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard !value.isEmpty, value.utf8.count <= bytes, value.count <= maximum else { return nil }
        var printable = false
        for scalar in value.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return nil
            case .format, .nonspacingMark, .spaceSeparator: break
            default: printable = true
            }
        }
        return printable ? value : nil
    }
}
