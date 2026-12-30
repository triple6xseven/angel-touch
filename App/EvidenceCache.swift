// SPDX-License-Identifier: MIT
import Foundation
import Darwin
import EditingCore

/// Local disposable evidence cache, independent of project persistence. The
/// source identity assumes app-owned, immutable staged originals; metadata is
/// NOT a cryptographic proof of file content. Callers must compare a fresh key
/// before accepting a hit and again after any uncached media decode.
actor EvidenceCache {
    static let shared = EvidenceCache()

    // Bump when sampling, normalization or the stored observation semantics
    // change. Ranking/UI changes alone need not invalidate these measurements.
    private nonisolated static let algorithmVersion = 2
    private nonisolated static let indexVersion = 1
    private nonisolated static let maxBytes = 8 * 1024 * 1024
    private nonisolated static let maxEntries = 24

    struct FileTime: Codable, Hashable, Sendable {
        let seconds: Int64
        let nanoseconds: Int64

        fileprivate var valid: Bool { (0..<1_000_000_000).contains(nanoseconds) }
    }

    /// No source paths/names, raw frames, audio buffers, transcripts or tags.
    /// Device/inode/time fields detect ordinary replacement or mutation of
    /// originals without rehashing a potentially several-GB recording.
    struct Key: Codable, Hashable, Sendable {
        let algorithmVersion: Int
        let assetID: UUID
        let startTicks: Int64
        let durationTicks: Int64
        let device: Int64
        let inode: UInt64
        let bytes: Int64
        let modified: FileTime
        let created: FileTime
        let changed: FileTime

        fileprivate var valid: Bool {
            algorithmVersion == EvidenceCache.algorithmVersion && startTicks >= 0
                && durationTicks > 0 && durationTicks <= Int64(Project.timescale) * 900
                && !startTicks.addingReportingOverflow(durationTicks).overflow
                && inode != 0 && bytes > 0 && modified.valid && created.valid && changed.valid
        }
    }

    private struct Entry: Codable {
        let key: Key
        let tape: EvidenceTape
    }

    private struct Index: Codable {
        let version: Int
        let entries: [Entry]

        private enum CodingKeys: String, CodingKey { case version, entries }

        init(version: Int, entries: [Entry]) {
            self.version = version
            self.entries = entries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            guard version == EvidenceCache.indexVersion else {
                throw DecodingError.dataCorruptedError(forKey: .version, in: container,
                                                       debugDescription: "Unsupported evidence cache index")
            }
            var input = try container.nestedUnkeyedContainer(forKey: .entries)
            var decoded: [Entry] = []
            var seen = Set<Key>()
            if let count = input.count {
                guard (0...EvidenceCache.maxEntries).contains(count) else {
                    throw DecodingError.dataCorruptedError(in: input,
                                                           debugDescription: "Too many cached tapes")
                }
                decoded.reserveCapacity(count)
            }
            while !input.isAtEnd {
                guard decoded.count < EvidenceCache.maxEntries else {
                    throw DecodingError.dataCorruptedError(in: input,
                                                           debugDescription: "Too many cached tapes")
                }
                let entry = try input.decode(Entry.self)
                guard EvidenceCache.valid(entry), seen.insert(entry.key).inserted else {
                    throw DecodingError.dataCorruptedError(in: input,
                                                           debugDescription: "Invalid or repeated cache key")
                }
                decoded.append(entry)
            }
            entries = decoded
        }
    }

    private var entries: [Entry] = [] // most recently used first
    // Motion-only measurements remain a distinct, memory-only namespace.
    // Owning both here makes Clear and admission atomic across namespaces.
    private var motionEntries: [Entry] = []
    private var generation=UUID()
    private var opened = false

    func scanAdmission() -> UUID { generation }

    private init() {}

    /// Obtain a fresh POSIX identity for exactly
    /// Application Support/ZXC-Media/<asset UUID>/original/<original file>.
    /// Reject paths outside that layout and symlinks/hardlinks. Only stat the
    /// staged original, not the user-selected import provider or its content.
    nonisolated static func key(for url: URL, assetID: UUID,
                               startTicks: Int64, durationTicks: Int64) -> Key? {
        guard url.isFileURL, startTicks >= 0, durationTicks > 0,
              durationTicks <= Int64(Project.timescale) * 900,
              !startTicks.addingReportingOverflow(durationTicks).overflow,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let canonicalSupport = support.standardizedFileURL.resolvingSymlinksInPath()
        let root = canonicalSupport.appendingPathComponent("ZXC-Media", isDirectory: true)
        let assetDirectory = root.appendingPathComponent(assetID.uuidString, isDirectory: true)
        let originalDirectory = assetDirectory.appendingPathComponent("original", isDirectory: true)
        // iOS's system-provided container path may be spelled /var or
        // /private/var; permit that trusted alias, not a symlink introduced
        // inside ZXC-Media or any staged asset directory.
        let originalAlias = support.standardizedFileURL
            .appendingPathComponent("ZXC-Media", isDirectory: true)
            .appendingPathComponent(assetID.uuidString, isDirectory: true)
            .appendingPathComponent("original", isDirectory: true)
        let candidate = url.standardizedFileURL
        let parent = candidate.deletingLastPathComponent().path
        let filename = candidate.lastPathComponent
        guard url.path == candidate.path, !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.contains("\\"), !filename.utf8.contains(0),
              parent == originalDirectory.path || parent == originalAlias.path,
              isDirectory(root), isDirectory(assetDirectory), isDirectory(originalDirectory)
        else { return nil }
        let original = originalDirectory.appendingPathComponent(filename, isDirectory: false)
        guard let info = statItem(original), isPrivateRegularFile(info), info.st_size > 0 else { return nil }
        let value = Key(algorithmVersion: algorithmVersion, assetID: assetID, startTicks: startTicks,
                        durationTicks: durationTicks, device: Int64(info.st_dev), inode: UInt64(info.st_ino),
                        bytes: Int64(info.st_size), modified: time(info.st_mtimespec),
                        created: time(info.st_birthtimespec), changed: time(info.st_ctimespec))
        return value.valid ? value : nil
    }

    func load(_ key: Key, admitted: UUID) -> EvidenceTape? {
        guard admitted==generation,key.valid, !Task.isCancelled else { return nil }
        openIfNeeded()
        guard !Task.isCancelled, let position = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = entries.remove(at: position)
        guard Self.valid(entry) else { return nil }
        // An in-process hit updates recency without rewriting up to 8 MiB of
        // data. The next store/removal publishes the latest order atomically.
        entries.insert(entry, at: 0)
        return entry.tape
    }

    func store(_ tape: EvidenceTape, for key: Key, admitted: UUID) {
        let entry = Entry(key: key, tape: tape)
        guard admitted==generation,Self.valid(entry), !Task.isCancelled else { return }
        openIfNeeded()
        guard !Task.isCancelled else { return }
        var next = entries.filter { $0.key != key }
        next.insert(entry, at: 0)
        if next.count > Self.maxEntries { next.removeLast(next.count - Self.maxEntries) }
        if let bounded = write(next), !Task.isCancelled { entries = bounded }
    }

    func remove(_ key: Key, admitted: UUID) {
        guard admitted==generation else{return}
        openIfNeeded()
        let next = entries.filter { $0.key != key }
        if next.count != entries.count {
            // Forget stale in-process evidence even if persistence fails.
            entries = next
            _ = write(next)
        }
    }

    func loadMotion(_ key: Key, admitted: UUID) -> EvidenceTape? {
        guard admitted==generation,key.valid,!Task.isCancelled,
              let i=motionEntries.firstIndex(where:{$0.key==key}) else{return nil}
        let entry=motionEntries.remove(at:i)
        guard Self.valid(entry) else{return nil}
        motionEntries.insert(entry,at:0)
        return entry.tape
    }

    func storeMotion(_ tape: EvidenceTape, for key: Key, admitted: UUID) {
        let entry=Entry(key:key,tape:tape)
        guard admitted==generation,!Task.isCancelled,Self.valid(entry),
              tape.samples.allSatisfy({$0.audioRMS==nil && $0.textEvidence==nil}) else{return}
        motionEntries.removeAll{$0.key==key}
        motionEntries.insert(entry,at:0)
        if motionEntries.count>3 {motionEntries.removeLast()}
    }

    func removeMotion(_ key: Key, admitted: UUID) {
        guard admitted==generation else{return}
        motionEntries.removeAll{$0.key==key}
    }

    struct StorageUsage: Sendable {
        let diskBytes: Int64
        let sessionEntries: Int
        let canClear: Bool
    }

    /// The OS can purge the index or a write may fail while decoded evidence
    /// stays in memory. Zero bytes on disk does not mean there is nothing to clear.
    func storageUsage() throws -> StorageUsage {
        let index = try Self.checkedIndex()
        let sessionEntries=entries.count+motionEntries.count
        return StorageUsage(diskBytes: Int64(index?.1.st_size ?? 0),sessionEntries:sessionEntries,
                            canClear: index != nil || sessionEntries>0)
    }

    func clear() throws {
        // Even if unlink fails, the old scans cannot repopulate memory.
        // New analysis may populate the new generation.
        generation=UUID()
        entries.removeAll();motionEntries.removeAll()
        opened = true
        guard let (file, _) = try Self.checkedIndex() else { return }
        // Only remove this cache's single file; never recursively remove a
        // directory or call removeItem on a project or source asset.
        try file.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileWriteInvalidFileName) }
            if Darwin.unlink(path) != 0 && errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        }
    }

    /// Distinguish an absent index (an empty cache) from inability to inspect it.
    private nonisolated static func checkedIndex() throws -> (URL, stat)? {
        func checkedStat(_ url: URL) throws -> stat? {
            try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw CocoaError(.fileReadInvalidFileName) }
                var info = stat()
                if Darwin.lstat(path, &info) == 0 { return info }
                let code = errno
                if code == ENOENT { return nil }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
        }
        guard let directory = directoryURL() else { throw CocoaError(.fileReadUnknown) }
        guard let parent = try checkedStat(directory) else { return nil }
        guard fileType(parent) == mode_t(S_IFDIR) else { throw CocoaError(.fileReadNoPermission) }
        let url = directory.appendingPathComponent("index.plist", isDirectory: false)
        guard let info = try checkedStat(url) else { return nil }
        guard isPrivateRegularFile(info) else { throw CocoaError(.fileReadNoPermission) }
        return (url, info)
    }

    private nonisolated static func valid(_ entry: Entry) -> Bool {
        guard entry.key.valid else { return false }
        // EvidenceTape's initializer/decoder already validates every scalar,
        // time, channel and sample-count bound. Tie the tape to this exact
        // selected range as well, allowing only floating-point roundoff.
        let duration = Double(entry.key.durationTicks) / Double(Project.timescale)
        return entry.tape.duration.isFinite && abs(entry.tape.duration - duration) <= 1e-9
    }

    private func openIfNeeded() {
        guard !opened else { return }
        opened = true
        guard let file = Self.indexURL(create: false), let info = Self.statItem(file),
              Self.isPrivateRegularFile(info), info.st_size > 0, info.st_size <= Int64(Self.maxBytes),
              let handle = try? FileHandle(forReadingFrom: file) else { return }
        defer { try? handle.close() }
        // Bound both the advertised size and actual read, including a file
        // altered between stat and open. Bad/truncated/old data is a cache miss.
        do {
            guard let data = try handle.read(upToCount: Self.maxBytes + 1),
                  data.count <= Self.maxBytes,
                  data.starts(with: Data("bplist00".utf8)),
                  let index = try? PropertyListDecoder().decode(Index.self, from: data)
            else { return }
            entries = index.entries
        } catch { return }
    }

    private func write(_ proposed: [Entry]) -> [Entry]? {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        // One atomically-replaced file limits the entire dedicated cache, not
        // just each record. Eviction drops only these cached evidence tapes;
        // never touch a source asset, project file, or unrelated cache entry.
        var bounded = proposed
        while !Task.isCancelled {
            let index = Index(version: Self.indexVersion, entries: bounded)
            if let data = try? encoder.encode(index), data.count <= Self.maxBytes {
                // Best-effort persistence; keep the same bounded in-memory
                // cache if the OS has purged or disallowed the cache directory.
                guard !Task.isCancelled else { return nil }
                if let file = Self.indexURL(create: true) {
                    let existing = Self.statItem(file)
                    if (existing.map(Self.isPrivateRegularFile) ?? true), !Task.isCancelled {
                        try? data.write(to: file, options: .atomic)
                    }
                }
                return Task.isCancelled ? nil : bounded
            }
            guard !bounded.isEmpty else { return nil }
            bounded.removeLast()
        }
        return nil
    }

    private nonisolated static func directoryURL() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("ZXC-EvidenceCache-v1", isDirectory: true)
    }

    private nonisolated static func indexURL(create: Bool) -> URL? {
        let fm = FileManager.default
        guard let directory = directoryURL() else { return nil }
        if let info = statItem(directory) {
            guard fileType(info) == mode_t(S_IFDIR) else { return nil }
        } else {
            guard create else { return nil }
            do { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
            catch { return nil }
            guard isDirectory(directory) else { return nil }
        }
        return directory.appendingPathComponent("index.plist", isDirectory: false)
    }

    private nonisolated static func statItem(_ url: URL) -> stat? {
        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.lstat(path, &info)
        }
        return status == 0 ? info : nil
    }

    private nonisolated static func fileType(_ info: stat) -> mode_t {
        info.st_mode & mode_t(S_IFMT)
    }

    private nonisolated static func isDirectory(_ url: URL) -> Bool {
        guard let info = statItem(url) else { return false }
        return fileType(info) == mode_t(S_IFDIR)
    }

    private nonisolated static func isPrivateRegularFile(_ info: stat) -> Bool {
        fileType(info) == mode_t(S_IFREG) && info.st_nlink == 1
    }

    private nonisolated static func time(_ value: timespec) -> FileTime {
        FileTime(seconds: Int64(value.tv_sec), nanoseconds: Int64(value.tv_nsec))
    }
}
