// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Local named layouts are independent of projects and their media.
/// Imports are data only. No path, URL or new command can be created by a profile.
public struct TimelineShortcutProfiles: Equatable, Sendable {
    public static let maximumProfiles = 12
    public static let maximumNameLength = 32
    public static let maximumProfileBytes = 16_384
    private static let maximumLibraryBytes = (maximumProfiles + 2) * maximumProfileBytes
    // Independent scenes in the app can hold different snapshots.
    private static let mutationLock = NSLock()

    public enum Issue: Error, Equatable, Sendable {
        case invalidName, duplicateName, full, stale, invalidArchive, invalidFile
    }

    public struct Change: Equatable, Sendable {
        public let command: TimelineCommand
        public let before: TimelineShortcut?
        public let after: TimelineShortcut?
    }

    public struct Profile: Equatable, Sendable, Identifiable {
        public let name: String
        public let layout: TimelineKeyboard
        public var id: String { name }

        public init(name: String, layout: TimelineKeyboard) throws {
            guard name.utf8.count <= 256, !name.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                    || "/\\:".unicodeScalars.contains($0)
            }) else { throw Issue.invalidName }
            let value = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                .precomposedStringWithCanonicalMapping
            guard !value.isEmpty, value != ".", value != "..", value.count <= maximumNameLength,
                  value.utf8.count <= 96 else { throw Issue.invalidName }
            self.name = value
            self.layout = layout
        }

        fileprivate var nameKey: String {
            name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
                .precomposedStringWithCanonicalMapping
        }

        fileprivate func object() throws -> [String: Any] {
            ["version": 1, "name": name, "layout": try JSONSerialization.jsonObject(with: layout.encoded())]
        }
        public func json() throws -> Data { try Wire.bytes(object()) }

        public init(json: Data) throws {
            try self.init(object: Wire.object(json, limit: maximumProfileBytes))
        }
        fileprivate init(object: [String: Any]) throws {
            guard Set(object.keys) == ["version", "name", "layout"], Wire.versionOne(object),
                  let name = object["name"] as? String else { throw Issue.invalidArchive }
            try self.init(name: name, layout: Wire.layout(object["layout"]))
        }

        public static func read(from file: URL) throws -> Self {
            guard let data = try Wire.readFile(file, limit: maximumProfileBytes) else { throw Issue.invalidFile }
            return try Self(json: data)
        }
    }

    public private(set) var profiles: [Profile] = []
    public private(set) var previous: TimelineKeyboard?
    public init() {}

    public static func changes(from before: TimelineKeyboard, to after: TimelineKeyboard) -> [Change] {
        TimelineCommand.allCases.compactMap { command in
            before[command] == after[command] ? nil : Change(command: command, before: before[command], after: after[command])
        }
    }

    public mutating func add(_ profile: Profile) throws {
        guard !profiles.contains(where: { $0.nameKey == profile.nameKey }) else { throw Issue.duplicateName }
        guard profiles.count < Self.maximumProfiles else { throw Issue.full }
        profiles.append(profile)
    }

    public mutating func remove(_ exact: Profile) throws {
        guard let i = profiles.firstIndex(of: exact) else { throw Issue.stale }
        profiles.remove(at: i)
    }

    public static func load(from file: URL) throws -> Self {
        guard let data = try Wire.readFile(file, limit: maximumLibraryBytes) else { return Self() }
        let root = try Wire.object(data, limit: maximumLibraryBytes)
        guard Set(root.keys).isSubset(of: ["version", "profiles", "previous"]), Wire.versionOne(root),
              let items = root["profiles"] as? [[String: Any]], items.count <= maximumProfiles else {
            throw Issue.invalidArchive
        }
        var result = Self()
        for item in items { try result.add(Profile(object: item)) }
        if let prior = root["previous"] { result.previous = try Wire.layout(prior) }
        return result
    }

    private func persist(to file: URL) throws {
        var root: [String: Any] = ["version": 1, "profiles": try profiles.map { try $0.object() }]
        if let previous { root["previous"] = try JSONSerialization.jsonObject(with: previous.encoded()) }
        let data = try Wire.bytes(root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    public func write(to file: URL, replacing expected: Self) throws {
        try Self.mutationLock.withLock {
            guard try Self.load(from: file) == expected else { throw Issue.stale }
            try persist(to: file)
        }
    }

    /// The caller commits the active layout atomically. If that commit fails,
    /// the previous restore point is reinstated; no in-memory state is published.
    public mutating func install(_ layout: TimelineKeyboard, replacing active: TimelineKeyboard,
                                 at file: URL, apply: (TimelineKeyboard) throws -> Void) throws {
        try Self.mutationLock.withLock {
            guard try Self.load(from: file) == self else { throw Issue.stale }
            guard layout != active else { return }
            var next = self
            next.previous = active
            try next.persist(to: file)
            do { try apply(layout) }
            catch {
                try self.persist(to: file)
                throw error
            }
            self = next
        }
    }

    /// The editor opens a particular byte snapshot, including the absence of a
    /// settings file. A fallback layout has no implicit permission to overwrite
    /// unreadable settings or a newer format from another version of the app.
    public struct ActiveKeys: Sendable {
        private static let writeLock = NSLock()
        private let file: URL
        private let original: Data?
        public let layout: TimelineKeyboard
        public let needsRecovery: Bool

        public init(file: URL) throws {
            self.file = file
            let current = try Wire.readFile(file, limit: maximumProfileBytes)
            original = current
            if let current, let root = try? Wire.object(current, limit: maximumProfileBytes),
               let decoded = try? Wire.layout(root) {
                layout = decoded
                needsRecovery = false
            } else {
                layout = TimelineKeyboard()
                needsRecovery = current != nil
            }
        }

        private init(file: URL, original: Data, layout: TimelineKeyboard) {
            self.file = file
            self.original = original
            self.layout = layout
            needsRecovery = false
        }

        public func saving(_ updated: TimelineKeyboard) throws -> Self {
            guard !needsRecovery else { throw Issue.invalidArchive }
            return try replace(with: updated)
        }

        public func recoverDefaults() throws -> Self {
            guard needsRecovery, original != nil else { throw Issue.stale }
            return try replace(with: TimelineKeyboard())
        }

        private func replace(with updated: TimelineKeyboard) throws -> Self {
            let bytes = try updated.encoded()
            return try Self.writeLock.withLock {
                let directory = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                guard try Wire.readFile(file, limit: maximumProfileBytes) == original else { throw Issue.stale }
                if needsRecovery, let original {
                    let backup = directory.appendingPathComponent("TimelineKeys-recovery-\(UUID().uuidString).json")
                    try original.write(to: backup, options: .withoutOverwriting)
                    guard try Wire.readFile(backup, limit: maximumProfileBytes) == original,
                          try Wire.readFile(file, limit: maximumProfileBytes) == original else { throw Issue.stale }
                }
                try bytes.write(to: file, options: .atomic)
                return Self(file: file, original: bytes, layout: updated)
            }
        }
    }

    private enum Wire {
        static func bytes(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        }

        static func versionOne(_ object: [String: Any]) -> Bool {
            guard let v = object["version"] as? NSNumber else { return false }
            return String(cString: v.objCType) != "c" && v == 1
        }

        static func layout(_ object: Any?) throws -> TimelineKeyboard {
            guard let map = object as? [String: Any], Set(map.keys) == ["keys","version"], versionOne(map),
                  let keys = map["keys"] as? [String: Any], keys.count <= TimelineCommand.allCases.count,
                  keys.values.allSatisfy({ value in
                      guard let shortcut = value as? [String: Any] else { return false }
                      return Set(shortcut.keys) == ["key", "modifiers"]
                  }) else { throw Issue.invalidArchive }
            // Reuse key, modifier, conflict and reserved-combination checks.
            return try TimelineKeyboard(saved: bytes(map))
        }

        static func object(_ data: Data, limit: Int) throws -> [String: Any] {
            guard !data.isEmpty, data.count <= limit else { throw Issue.invalidArchive }
            try rejectDuplicateKeys(data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Issue.invalidArchive }
            return object
        }

        // Foundation otherwise silently keeps one of two identically named
        // fields. Validate names before dictionary construction, including JSON
        // escapes; let the actual JSON parser validate the rest of the grammar.
        static func rejectDuplicateKeys(_ data: Data) throws {
            let bytes = Array(data)
            var seen: [Set<String>] = []
            var i = 0
            while i < bytes.count {
                switch bytes[i] {
                case 123, 91:
                    guard seen.count < 12 else { throw Issue.invalidArchive }
                    seen.append([])
                case 125, 93:
                    guard !seen.isEmpty else { throw Issue.invalidArchive }
                    seen.removeLast()
                case 34:
                    let start = i
                    i += 1
                    var escaped = false
                    while i < bytes.count, bytes[i] != 34 {
                        if bytes[i] == 92 { escaped = true; i += 1 }
                        i += 1
                    }
                    guard i < bytes.count else { throw Issue.invalidArchive }
                    var next = i + 1
                    while next < bytes.count, [9,10,13,32].contains(bytes[next]) { next += 1 }
                    if next < bytes.count, bytes[next] == 58 {
                        guard !seen.isEmpty, i-start <= 512 else { throw Issue.invalidArchive }
                        let key = escaped
                            ? try JSONDecoder().decode(String.self, from: Data(bytes[start...i]))
                            : String(decoding: bytes[(start+1)..<i], as: UTF8.self)
                        guard seen[seen.count-1].insert(key).inserted else { throw Issue.invalidArchive }
                    }
                default: break
                }
                i += 1
            }
            guard seen.isEmpty else { throw Issue.invalidArchive }
            // Only our UTF-8 transfer format is accepted; a UTF-16 document
            // would bypass the byte-level duplicate-key check.
            guard !bytes.contains(0), String(bytes: bytes, encoding: .utf8) != nil else { throw Issue.invalidArchive }
        }

        // Check the opened descriptor rather than trusting pre-open metadata.
        // A FIFO can never block the importer or a large file exhaust its memory.
        static func readFile(_ file: URL, limit: Int) throws -> Data? {
            guard file.isFileURL, file.host == nil || file.host == "" || file.host == "localhost",
                  file.query == nil, file.fragment == nil, !file.path.utf8.contains(0) else { throw Issue.invalidFile }
            let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw Issue.invalidFile
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_nlink == 1, info.st_size > 0, info.st_size <= limit else { throw Issue.invalidFile }
            var result = Data()
            while result.count <= limit {
                guard let chunk = try handle.read(upToCount: limit + 1 - result.count), !chunk.isEmpty else { break }
                result.append(chunk)
            }
            guard result.count == info.st_size, result.count <= limit else { throw Issue.invalidFile }
            return result
        }
    }
}
