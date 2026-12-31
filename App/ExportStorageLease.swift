// SPDX-License-Identifier: MIT
import CryptoKit
import Darwin
import Foundation
import EditingCore

enum ExportStorageIssue: LocalizedError {
    case busy
    var errorDescription: String? {
        "This export queue is open in another editor. Close that editor before opening the queue here."
    }
}

/// Keep directory operations relative to a pinned descriptor. Never traverse
/// a symlink supplied in place of a UUID folder, a marker or a movie.
final class ExportStorageDirectory: @unchecked Sendable {
    let descriptor: Int32
    let url: URL
    let identity: String

    init(_ url: URL, parent: ExportStorageDirectory? = nil) throws {
        guard url.isFileURL, !url.path.utf8.contains(0) else { throw ExportIssue.archive }
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
        let fd: Int32
        if let parent {
            fd = Darwin.openat(parent.descriptor, url.lastPathComponent, flags, mode_t(0))
        } else {
            var path = url.path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            fd = Darwin.open(path, flags)
        }
        guard fd >= 0 else { throw ExportIssue.archive }
        var actual = stat()
        guard Darwin.fstat(fd, &actual) == 0, let current = ExportFileStamp.info(url),
              Self.sameFile(current, actual), actual.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            Darwin.close(fd)
            throw ExportIssue.archive
        }
        self.url = url
        descriptor = fd
        identity = Self.key(actual)
    }

    deinit { Darwin.close(descriptor) }

    private static func key(_ value: stat) -> String {
        "\(value.st_dev)/\(value.st_ino)/\(value.st_birthtimespec.tv_sec)/\(value.st_birthtimespec.tv_nsec)"
    }

    private static func sameFile(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink
    }

    func check() throws {
        guard let current = ExportFileStamp.info(url), Self.key(current) == identity,
              current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw ExportIssue.archive }
    }

    func info(_ name: String) throws -> stat? {
        guard !name.contains("/"), !name.utf8.contains(0), name != ".", name != ".." else { throw ExportIssue.archive }
        var value = stat()
        if Darwin.fstatat(descriptor, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
        guard errno == ENOENT else { throw ExportIssue.archive }
        return nil
    }

    private func regular(_ name: String) throws -> FileHandle {
        guard let entry = try info(name), entry.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              entry.st_nlink == 1 else { throw ExportIssue.archive }
        let fd = Darwin.openat(descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, mode_t(0))
        guard fd >= 0 else { throw ExportIssue.archive }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try check(handle, name)
        return handle
    }

    func check(_ handle: FileHandle, _ name: String) throws {
        var actual = stat()
        guard Darwin.fstat(handle.fileDescriptor, &actual) == 0,
              actual.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), actual.st_nlink == 1,
              let current = try info(name), Self.sameFile(actual, current) else { throw ExportIssue.archive }
    }

    func read(_ name: String, limit: Int = 8192) throws -> Data {
        guard let item = try info(name), item.st_size > 0, item.st_size <= limit else { throw ExportIssue.archive }
        let input = try regular(name)
        let size = Int(item.st_size)
        var data = Data()
        data.reserveCapacity(size)
        while data.count < size {
            guard let block = try input.read(upToCount: size - data.count), !block.isEmpty
            else { throw ExportIssue.archive }
            data.append(block)
        }
        guard try info(name)?.st_size == item.st_size else { throw ExportIssue.archive }
        try check(input, name)
        return data
    }

    /// The caller can never replace an existing proof. Publish only after
    /// writing the complete payload and synchronizing it to backing storage.
    func writeOnce(_ data: Data, to name: String) throws {
        try check()
        let temporary = ".angel-new-" + UUID().uuidString
        let flags = O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.openat(descriptor, temporary, flags, mode_t(0o600))
        guard fd >= 0 else { throw ExportIssue.archive }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            if (try? check(handle, temporary)) != nil { _ = Darwin.unlinkat(descriptor, temporary, 0) }
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try check(handle, temporary)
        try moveExclusively(temporary, to: name)
        // Persist the directory entry where directory fsync is supported.
        _ = Darwin.fsync(descriptor)
    }

    func moveExclusively(_ source: String, to destination: String) throws {
        guard Darwin.renameatx_np(descriptor, source, descriptor, destination, UInt32(RENAME_EXCL)) == 0
        else { throw ExportIssue.archive }
    }

    /// An exchange after validation must not delete an unrelated file. Hold
    /// the inode open and check the moved entry again before unlinking it.
    func remove(_ name: String, matching expected: Data) throws {
        try check()
        let opened = try regular(name)
        guard try ExportFileStamp(url.appendingPathComponent(name)).identity == expected,
              let before = try info(name) else { throw ExportIssue.result }
        try check(opened, name)
        let temporary = ".angel-remove-" + UUID().uuidString
        try moveExclusively(name, to: temporary)
        do {
            try check(opened, temporary)
            guard let moved = try info(temporary), Self.sameFile(before, moved),
                  before.st_size == moved.st_size,
                  before.st_mtimespec.tv_sec == moved.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == moved.st_mtimespec.tv_nsec,
                  Darwin.unlinkat(descriptor, temporary, 0) == 0 else { throw ExportIssue.result }
        } catch {
            // A replacement at the original name also stays untouched.
            try? moveExclusively(temporary, to: name)
            throw error
        }
    }
}

/// Also exclude a second scene in this process by directory identity. The
/// reservation survives path aliases and replacement of the lock directory entry.
private final class ExportStorageReservation: @unchecked Sendable {
    private final class Reservations: @unchecked Sendable {
        let mutex = NSLock()
        var ids = Set<String>()
    }

    private static let active = Reservations()
    private let id: String

    init(_ id: String) throws {
        guard Self.active.mutex.withLock({ Self.active.ids.insert(id).inserted })
        else { throw ExportStorageIssue.busy }
        self.id = id
    }

    deinit { _ = Self.active.mutex.withLock { Self.active.ids.remove(id) } }
}

/// Copies of one ExportMovieFiles share the same open-file description.
/// A new instance must acquire the lock before reading any existing journal.
/// Closing the last descriptor (including process death) releases the lock.
final class ExportStorageLease: @unchecked Sendable {
    let root: ExportStorageDirectory
    private let reservation: ExportStorageReservation
    private let lock: FileHandle
    /// Persist only the digest. The project already lives in the journal, and
    /// status / timestamps change as an attempt progresses. Equal UUIDs alone
    /// cannot authorize reuse of a receipt after the journal is damaged.
    private struct Recipe: Encodable, Equatable {
        let snapshot: BackgroundExportSnapshot
        let preset: ExportPreset
        let title: String
    }

    private let recipeLock = NSLock()
    private var recipes: [UUID: (Recipe, Data)] = [:]

    func recipeDigest(_ job: ExportJob) throws -> Data {
        let request = Recipe(snapshot: job.snapshot, preset: job.preset, title: job.title)
        if let cached = recipeLock.withLock({ recipes[job.id] }), cached.0 == request { return cached.1 }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(request)
        let result = Data(SHA256.hash(data: bytes))
        recipeLock.withLock {
            if recipes.count >= 12, recipes[job.id] == nil, let first = recipes.keys.first {
                recipes.removeValue(forKey: first)
            }
            recipes[job.id] = (request, result)
        }
        return result
    }

    private let inspectionLock = NSLock()
    private var latestInspection: (UUID, ExportFileInfo)?
    private let key: SymmetricKey
    private let keyIdentity: Data
    private static let lockName = ".angel-queue.lock"
    private static let keyName = ".angel-storage-key-v1"

    init(root: ExportStorageDirectory) throws {
        self.root = root
        reservation = try ExportStorageReservation(root.identity)
        if let existing = try root.info(Self.lockName) {
            guard existing.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  existing.st_nlink == 1 else { throw ExportIssue.archive }
        }
        let flags = O_CREAT | O_RDWR | O_NONBLOCK | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC
        let fd = Darwin.openat(root.descriptor, Self.lockName, flags, mode_t(0o600))
        guard fd >= 0 else {
            if errno == EWOULDBLOCK || errno == EAGAIN { throw ExportStorageIssue.busy }
            throw ExportIssue.archive
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try root.check(handle, Self.lockName)
        lock = handle
        // This key is local to the queue and independent of the journal.
        // A directory with only a plausible name cannot manufacture a receipt.
        if try root.info(Self.keyName) == nil {
            let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try root.writeOnce(bytes, to: Self.keyName)
        }
        let keyURL = root.url.appendingPathComponent(Self.keyName)
        let identity = try ExportFileStamp(keyURL).identity
        let data = try root.read(Self.keyName, limit: 32)
        guard data.count == 32, try ExportFileStamp(keyURL).identity == identity else { throw ExportIssue.archive }
        keyIdentity = identity
        key = SymmetricKey(data: data)
    }

    deinit { try? lock.close() }

    func check() throws {
        try root.check()
        try root.check(lock, Self.lockName)
        guard try ExportFileStamp(root.url.appendingPathComponent(Self.keyName)).identity == keyIdentity
        else { throw ExportIssue.archive }
    }

    // There is a single serial worker. A fabricated ExportFileInfo or a stale
    // value from a previous lease cannot authorize a recovery receipt.
    func recordInspection(_ id: UUID, _ movie: ExportFileInfo) {
        inspectionLock.withLock { latestInspection = (id, movie) }
    }

    func inspected(_ id: UUID, _ movie: ExportFileInfo) -> Bool {
        inspectionLock.withLock { latestInspection?.0 == id && latestInspection?.1 == movie }
    }

    func write<T: Encodable>(_ value: T, to folder: ExportStorageDirectory, name: String) throws {
        try check()
        let payload = try JSONEncoder().encode(value)
        let signature = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        try folder.writeOnce(Data(signature) + payload, to: name)
    }

    func read<T: Decodable>(_ type: T.Type, from folder: ExportStorageDirectory, name: String) throws -> T {
        try check()
        let record = try folder.read(name)
        let payload = Data(record.dropFirst(32))
        guard record.count > 32,
              HMAC<SHA256>.isValidAuthenticationCode(record.prefix(32), authenticating: payload, using: key) else {
            throw ExportIssue.archive
        }
        return try JSONDecoder().decode(type, from: payload)
    }
}
