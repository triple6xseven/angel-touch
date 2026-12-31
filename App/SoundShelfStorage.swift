// SPDX-License-Identifier: MIT
import Foundation
import Darwin
import CryptoKit
import EditingCore

/// Each visible UUID directory is one complete sound. Temporary packages and
/// replaced records live outside the library in the app's temporary directory.
/// A crash on either side of a rename leaves no partial visible collection.
final class SoundShelfStorage {
    typealias Issue = SoundShelf.Issue
    typealias Item = SoundShelf.Item
    private static let record = "item.v1"
    private static let lockName = ".shelf.lock"
    private let root: Directory
    private let lock: FileHandle

    init(root folder: URL) throws {
        guard Self.local(folder), folder.path != "/", !["", ".", ".."].contains(folder.lastPathComponent) else {
            throw Issue.unavailable
        }
        let parent = try Directory(at: folder.deletingLastPathComponent())
        let root = try parent.child(folder.lastPathComponent, create: true)
        if let old = try root.info(Self.lockName) {
            guard Self.regular(old), old.st_size == 0 else { throw Issue.corrupt }
        }
        let flags = O_CREAT | O_RDWR | O_NONBLOCK | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.openat(root.fd, Self.lockName, flags, mode_t(0o600))
        guard fd >= 0 else {
            if errno == EAGAIN || errno == EWOULDBLOCK { throw Issue.busy }
            throw Issue.unavailable
        }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard try root.check(lock, Self.lockName).st_size == 0 else { throw Issue.corrupt }
        self.root = root
        self.lock = lock
    }

    deinit { try? lock.close() }

    private func checkLease() throws {
        try root.check()
        guard try root.check(lock, Self.lockName).st_size == 0 else { throw Issue.corrupt }
    }

    func snapshot() throws -> SoundShelf {
        try checkLease()
        var items: [Item] = []
        for name in try root.names(limit: SoundShelf.maximumItems + 1) where name != Self.lockName {
            try Task.checkCancellation()
            guard let id = UUID(uuidString: name), name == id.uuidString else { throw Issue.corrupt }
            let item = try autoreleasepool { try entry(id).item }
            items.append(item)
        }
        try checkLease()
        return try SoundShelf(items)
    }

    func conversionSource(_ item: Item) throws -> URL {
        try checkLease()
        guard try root.info(item.id.uuidString) != nil else { throw Issue.stale }
        let copy = try entry(item.id)
        guard copy.item == item else { throw Issue.stale }
        try copy.check()
        try checkLease()
        return copy.folder.url.appendingPathComponent(item.filename)
    }

    func verifiedURL(_ item: Item) throws -> URL {
        let copy = try verified(item)
        return copy.folder.url.appendingPathComponent(item.filename)
    }

    /// The caller imports through a read-only Files scope into a fresh inode.
    /// No path provided by Files is ever persisted in the shelf.
    func add(_ source: URL, title: String?, validating current: (@Sendable () -> Bool)? = nil) async throws -> Item {
        guard Self.local(source), current?() != false else { throw Issue.unavailable }
        let ext = try SoundShelf.fileExtension(source.pathExtension)
        let display: String
        if let title { display = try SoundShelf.title(title) }
        else {
            let base = String(source.deletingPathExtension().lastPathComponent.prefix(SoundShelf.maximumTitleLength))
            display = (try? SoundShelf.title(base)) ?? "Audio"
        }
        let shelf = try snapshot()
        guard shelf.items.count < SoundShelf.maximumItems else { throw Issue.full }
        let id = UUID()
        let filename = id.uuidString + "." + ext
        let temp = try Directory.temporary()
        let stage = try temp.child(Self.scratch(), create: true, exclusive: true)
        var media: FileHandle?
        var record: FileHandle?
        var published = false
        defer {
            if !published {
                if let media { stage.discard(media, filename) }
                if let record { stage.discard(record, Self.record) }
                temp.removeEmpty(stage)
            }
        }
        let output = try stage.create(filename)
        media = output
        let receipt = try await Self.importFile(source, to: output, remaining: SoundShelf.maximumBytes - shelf.bytes)
        guard current?() != false else { throw Issue.unavailable }
        guard !shelf.items.contains(where: { $0.digest == receipt.digest }) else { throw Issue.duplicate }
        try stage.check()
        guard try stage.check(output, filename).st_size == receipt.bytes else { throw Issue.writeFailed }
        let audioURL = stage.url.appendingPathComponent(filename)
        let duration = try await Self.validateAudio(audioURL)
        let item = try Item(id: id, title: display, duration: duration, bytes: receipt.bytes,
                            fileExtension: ext, digest: receipt.digest)
        try shelf.checkAdding(item)
        // Re-read the new file, rather than trusting the bytes sent to write().
        guard try Self.hash(output, size: item.bytes) == item.digest else { throw Issue.writeFailed }
        let saved = try stage.write(Self.encode(item), as: Self.record)
        record = saved
        let completed = Entry(item: item, folder: stage, media: output, record: saved)
        try completed.check()
        _ = Darwin.fsync(stage.fd)
        try checkLease()
        try Task.checkCancellation()
        guard current?() != false else { throw Issue.unavailable }
        try temp.move(stage, into: root, as: id.uuidString)
        published = true
        return item
    }

    func update(_ expected: Item, title: String, tags: [String], favorite: Bool) throws -> Item {
        let next = try expected.editing(title: title, tags: tags, favorite: favorite)
        let copy = try verified(expected)
        if next == expected { return expected }
        let temp = try Directory.temporary()
        let name = Self.scratch()
        let saved = try temp.write(Self.encode(next), as: name)
        defer { temp.discard(saved, name) }
        guard try Self.decode(saved) == next else { throw Issue.writeFailed }
        try checkLease()
        try copy.check()
        try temp.check()
        try temp.check(saved, name)
        try Task.checkCancellation()
        // Atomic exchange preserves the previous record until we confirm the
        // directory entries on both sides. Never overwrite an unexpected file.
        let swap = {
            Darwin.renameatx_np(temp.fd, name, copy.folder.fd, Self.record, UInt32(RENAME_SWAP))
        }
        guard swap() == 0 else { throw Issue.writeFailed }
        do {
            try temp.check(copy.record, name)
            try copy.folder.check(saved, Self.record)
        } catch {
            if (try? copy.folder.check(saved, Self.record)) != nil { _ = swap() }
            throw Issue.corrupt
        }
        _ = Darwin.fsync(copy.folder.fd)
        temp.discard(copy.record, name)
        return next
    }

    func remove(_ expected: Item) throws {
        let copy = try verified(expected)
        let temp = try Directory.temporary()
        let name = Self.scratch()
        try checkLease()
        try copy.check()
        try Task.checkCancellation()
        try root.move(copy.folder, into: temp, as: name)
        do {
            let moved = try temp.child(name)
            guard moved.isSame(as: copy.folder) else { throw Issue.corrupt }
            try Entry(item: expected, folder: moved, media: copy.media, record: copy.record).check()
            // Only the two confirmed local inodes may be unlinked. Never
            // recurse through a directory, even in this app's private tmp.
            guard moved.discard(copy.media, expected.filename) else { throw Issue.writeFailed }
            moved.discard(copy.record, Self.record)
            temp.removeEmpty(moved)
        } catch {
            _ = Darwin.renameatx_np(temp.fd, name, root.fd, expected.id.uuidString, UInt32(RENAME_EXCL))
            throw error
        }
    }

    private struct Entry {
        let item: Item
        let folder: Directory
        let media: FileHandle
        let record: FileHandle

        func check() throws {
            try folder.check()
            let names = try folder.names(limit: 2)
            guard Set(names) == [item.filename, SoundShelfStorage.record],
                  try folder.check(media, item.filename).st_size == item.bytes,
                  try folder.check(record, SoundShelfStorage.record).st_size > 32,
                  try SoundShelfStorage.decode(record) == item else { throw Issue.corrupt }
        }
    }

    private func entry(_ id: UUID) throws -> Entry {
        let folder = try root.child(id.uuidString)
        let record = try folder.open(Self.record)
        let item = try Self.decode(record)
        guard item.id == id else { throw Issue.corrupt }
        let media = try folder.open(item.filename)
        guard try folder.check(media, item.filename).st_size == item.bytes else { throw Issue.corrupt }
        return Entry(item: item, folder: folder, media: media, record: record)
    }

    private func verified(_ expected: Item) throws -> Entry {
        try checkLease()
        guard try root.info(expected.id.uuidString) != nil else { throw Issue.stale }
        let copy = try entry(expected.id)
        guard copy.item == expected else { throw Issue.stale }
        guard try Self.hash(copy.media, size: expected.bytes) == expected.digest else { throw Issue.corrupt }
        try copy.check()
        try checkLease()
        try Task.checkCancellation()
        return copy
    }

    private static func scratch() -> String { "Angel-Shelf-" + UUID().uuidString }

    private static func encode(_ item: Item) throws -> Data {
        let bytes = try item.encoded()
        return Data(SHA256.hash(data: bytes)) + bytes
    }

    private static func decode(_ file: FileHandle) throws -> Item {
        let limit = SoundShelf.maximumRecordBytes + 32
        var info = stat()
        guard Darwin.fstat(file.fileDescriptor, &info) == 0, info.st_size > 32, info.st_size <= limit else {
            throw Issue.corrupt
        }
        try file.seek(toOffset: 0)
        var data = Data()
        while data.count < info.st_size {
            guard let part = try file.read(upToCount: Int(info.st_size) - data.count), !part.isEmpty else {
                throw Issue.corrupt
            }
            data.append(part)
        }
        let body = Data(data.dropFirst(32))
        guard Data(SHA256.hash(data: body)) == data.prefix(32) else { throw Issue.corrupt }
        return try Item(encoded: body)
    }

    static func local(_ url: URL) -> Bool {
        url.isFileURL && ((url.host ?? "").isEmpty || url.host == "localhost") &&
            url.query == nil && url.fragment == nil && !url.path.utf8.contains(0)
    }

    static func regular(_ info: stat) -> Bool {
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
    }

    static func same(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    static func hash(_ input: FileHandle, size: Int64, copyingTo output: FileHandle? = nil) throws -> Data {
        guard size > 0, size <= SoundShelf.maximumFileBytes else { throw Issue.corrupt }
        var before = stat(), after = stat()
        guard Darwin.fstat(input.fileDescriptor, &before) == 0, regular(before), before.st_size == size else {
            throw Issue.corrupt
        }
        try input.seek(toOffset: 0)
        var digest = SHA256()
        var count: Int64 = 0
        while count < size {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let part = try input.read(upToCount: min(262_144, Int(size - count))), !part.isEmpty else {
                    throw Issue.corrupt
                }
                if let output {
                    do { try output.write(contentsOf: part) } catch { throw Issue.writeFailed }
                }
                digest.update(data: part)
                count += Int64(part.count)
            }
        }
        guard Darwin.fstat(input.fileDescriptor, &after) == 0, regular(after), same(before, after) else {
            throw Issue.corrupt
        }
        return Data(digest.finalize())
    }
}

private extension SoundShelfStorage {
    /// Each operation holds its directory open. All mutable entry names are
    /// constants or generated UUIDs and all lookups reject links.
    final class Directory {
        let fd: Int32
        let url: URL

        static func temporary() throws -> Directory {
            try Directory(at: FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath())
        }

        init(at url: URL, parent: Directory? = nil) throws {
            let path = url.standardizedFileURL.path
            guard SoundShelfStorage.local(url), path != "/" else { throw Issue.unavailable }
            let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
            let opened: Int32
            if let parent {
                opened = Darwin.openat(parent.fd, url.lastPathComponent, flags, mode_t(0))
            } else {
                // iOS commonly spells /private/var as /var in sandbox URLs.
                let canonical = url.resolvingSymlinksInPath().path
                guard canonical == path ||
                      ((path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) && "/private" + path == canonical)
                else { throw Issue.corrupt }
                opened = Darwin.open(canonical, flags)
            }
            guard opened >= 0 else { throw Issue.corrupt }
            self.fd = opened
            self.url = url
            try check()
        }

        deinit { Darwin.close(fd) }

        func check() throws {
            var current = stat(), pinned = stat()
            guard Darwin.lstat(url.path, &current) == 0, Darwin.fstat(fd, &pinned) == 0,
                  current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  current.st_dev == pinned.st_dev, current.st_ino == pinned.st_ino else { throw Issue.corrupt }
        }

        func isSame(as other: Directory) -> Bool {
            var a = stat(), b = stat()
            return Darwin.fstat(fd, &a) == 0 && Darwin.fstat(other.fd, &b) == 0 &&
                a.st_dev == b.st_dev && a.st_ino == b.st_ino
        }

        func child(_ name: String, create: Bool = false, exclusive: Bool = false) throws -> Directory {
            try check()
            if create, Darwin.mkdirat(fd, name, 0o700) != 0, exclusive || errno != EEXIST {
                throw Issue.writeFailed
            }
            return try Directory(at: url.appendingPathComponent(name, isDirectory: true), parent: self)
        }

        func info(_ name: String) throws -> stat? {
            var info = stat()
            if Darwin.fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
            guard errno == ENOENT else { throw Issue.unavailable }
            return nil
        }

        @discardableResult
        func check(_ file: FileHandle, _ name: String) throws -> stat {
            var opened = stat()
            guard let current = try info(name), SoundShelfStorage.regular(current),
                  Darwin.fstat(file.fileDescriptor, &opened) == 0, SoundShelfStorage.regular(opened),
                  SoundShelfStorage.same(current, opened) else { throw Issue.corrupt }
            return opened
        }

        func open(_ name: String) throws -> FileHandle {
            guard let prior = try info(name), SoundShelfStorage.regular(prior) else { throw Issue.corrupt }
            let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
            let file = Darwin.openat(fd, name, flags, mode_t(0))
            guard file >= 0 else { throw Issue.unavailable }
            let opened = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            guard try SoundShelfStorage.same(prior, check(opened, name)) else { throw Issue.corrupt }
            return opened
        }

        func create(_ name: String) throws -> FileHandle {
            let flags = O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW
            let file = Darwin.openat(fd, name, flags, mode_t(0o600))
            guard file >= 0 else { throw Issue.writeFailed }
            let opened = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try check(opened, name)
            return opened
        }

        func write(_ data: Data, as name: String) throws -> FileHandle {
            let file = try create(name)
            do {
                try file.write(contentsOf: data)
                try file.synchronize()
                guard try check(file, name).st_size == data.count else { throw Issue.writeFailed }
                return file
            } catch {
                discard(file, name)
                throw Issue.writeFailed
            }
        }

        @discardableResult
        func discard(_ file: FileHandle, _ name: String) -> Bool {
            guard (try? check(file, name)) != nil else { return false }
            return Darwin.unlinkat(fd, name, 0) == 0
        }

        func removeEmpty(_ folder: Directory) {
            let name = folder.url.lastPathComponent
            guard let candidate = try? child(name), candidate.isSame(as: folder) else { return }
            _ = Darwin.unlinkat(fd, name, AT_REMOVEDIR)
        }

        func move(_ source: Directory, into other: Directory, as name: String) throws {
            try check()
            try other.check()
            try source.check()
            let from = source.url.lastPathComponent
            guard try child(from).isSame(as: source),
                  Darwin.renameatx_np(fd, from, other.fd, name, UInt32(RENAME_EXCL)) == 0
            else { throw Issue.writeFailed }
            _ = Darwin.fsync(other.fd)
            _ = Darwin.fsync(fd)
        }

        func names(limit: Int) throws -> [String] {
            let listing = Darwin.openat(fd, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW, mode_t(0))
            guard listing >= 0 else { throw Issue.unavailable }
            guard let directory = Darwin.fdopendir(listing) else {
                Darwin.close(listing)
                throw Issue.unavailable
            }
            defer { Darwin.closedir(directory) }
            var entries = [String]()
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = Darwin.readdir(directory) else {
                    if errno != 0 { throw Issue.unavailable }
                    return entries
                }
                let length = Int(entry.pointee.d_namlen)
                var nameField = entry.pointee.d_name
                let name = withUnsafeBytes(of: &nameField) { String(decoding: $0.prefix(length), as: UTF8.self) }
                if name == "." || name == ".." { continue }
                guard entries.count < limit else { throw Issue.corrupt }
                entries.append(name)
            }
        }
    }
}
