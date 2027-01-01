// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum BatchCutoutProviderIssue: LocalizedError, Equatable, Sendable {
    case unsupportedFile, sizeLimit, changed
    public var errorDescription: String? {
        switch self {
        case .unsupportedFile: return "The selected provider does not expose a regular image file."
        case .sizeLimit: return "The selected image exceeds the bounded 64 MiB input budget."
        case .changed: return "The provider file changed while being copied."
        }
    }
}

/// A selected provider URL is only valid inside its import callback. Copy a
/// bounded representation to an independently owned UUID directory while
/// that callback is alive. Never use the original's name or mutate it.
/// The lease owns only the temporary copy and outlives asynchronous staging.
public final class BatchCutoutProviderLease: Sendable {
    public let url: URL
    private let directory: URL
    private let root: URL
    private let rootIdentity: DirectoryIdentity
    private let directoryIdentity: DirectoryIdentity

    private init(url: URL, directory: URL, root: URL,
                 rootIdentity: DirectoryIdentity, directoryIdentity: DirectoryIdentity) {
        self.url = url; self.directory = directory; self.root = root
        self.rootIdentity = rootIdentity; self.directoryIdentity = directoryIdentity
    }
    deinit {
        Self.retire(directory, root: root, rootIdentity: rootIdentity,
                    directoryIdentity: directoryIdentity)
    }

    public static func copy(_ source: URL, root: URL,
                            maximumBytes: Int64 = BatchCutoutJournal.maximumItemBytes) throws -> BatchCutoutProviderLease {
        try copy(source, root: root, maximumBytes: maximumBytes, afterOpening: {})
    }

    /// The hook is internal solely to deterministically exercise mutation
    /// after preflight. Production always supplies an empty hook.
    static func copy(_ source: URL, root: URL, maximumBytes: Int64,
                     afterOpening: () throws -> Void) throws -> BatchCutoutProviderLease {
        try Task.checkCancellation()
        guard (1...BatchCutoutJournal.maximumItemBytes).contains(maximumBytes),
              source.isFileURL, root.isFileURL else { throw BatchCutoutProviderIssue.unsupportedFile }
        let initial = try regularFile(source)
        guard initial.size <= maximumBytes else { throw BatchCutoutProviderIssue.sizeLimit }
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let rootIdentity = try directoryIdentity(root)
        // One provider copy is admitted at a time by the controller. An
        // old unowned root is not permission to accumulate another batch.
        guard try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).isEmpty else {
            throw BatchCutoutDiskIssue.busy
        }
        let directory = root.appendingPathComponent("provider-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let identity = try directoryIdentity(directory)
        var published = false
        defer {
            if !published {
                retire(directory, root: root, rootIdentity: rootIdentity, directoryIdentity: identity)
            }
        }
        guard owns(directory, root: root, rootIdentity: rootIdentity, directoryIdentity: identity) else {
            throw BatchCutoutProviderIssue.changed
        }
        let url = directory.appendingPathComponent("source.bin")
        guard fm.createFile(atPath: url.path, contents: nil) else { throw BatchCutoutProviderIssue.unsupportedFile }
        let fd = source.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        guard try fingerprint(fd: fd) == initial else { throw BatchCutoutProviderIssue.changed }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        try afterOpening()
        var copied: Int64 = 0
        while let chunk = try input.read(upToCount: Int(min(1024 * 1024, maximumBytes - copied + 1))), !chunk.isEmpty {
            try Task.checkCancellation()
            guard Int64(chunk.count) <= maximumBytes - copied else { throw BatchCutoutProviderIssue.sizeLimit }
            guard Int64(chunk.count) <= initial.size - copied else { throw BatchCutoutProviderIssue.changed }
            try output.write(contentsOf: chunk)
            copied += Int64(chunk.count)
        }
        let final = try regularFile(source)
        guard copied == initial.size, final == initial, try fingerprint(fd: fd) == initial else {
            throw BatchCutoutProviderIssue.changed
        }
        try Task.checkCancellation()
        guard owns(directory, root: root, rootIdentity: rootIdentity, directoryIdentity: identity) else {
            throw BatchCutoutProviderIssue.changed
        }
        let lease = BatchCutoutProviderLease(url: url, directory: directory, root: root,
                                             rootIdentity: rootIdentity, directoryIdentity: identity)
        published = true
        return lease
    }

    private struct Fingerprint: Equatable {
        let size: Int64
        let device: UInt64
        let inode: UInt64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64
        let changedSeconds: Int64
        let changedNanos: Int64
    }

    private static func regularFile(_ url: URL) throws -> Fingerprint {
        var metadata = stat()
        guard url.path.withCString({ lstat($0, &metadata) }) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return try fingerprint(metadata)
    }

    private static func fingerprint(fd: Int32) throws -> Fingerprint {
        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return try fingerprint(metadata)
    }

    private static func fingerprint(_ metadata: stat) throws -> Fingerprint {
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), metadata.st_size > 0 else {
            throw BatchCutoutProviderIssue.unsupportedFile
        }
#if canImport(Darwin)
        let modified = metadata.st_mtimespec, changed = metadata.st_ctimespec
#else
        let modified = metadata.st_mtim, changed = metadata.st_ctim
#endif
        return .init(size: Int64(metadata.st_size), device: UInt64(truncatingIfNeeded: metadata.st_dev),
                     inode: UInt64(truncatingIfNeeded: metadata.st_ino),
                     modifiedSeconds: Int64(modified.tv_sec), modifiedNanos: Int64(modified.tv_nsec),
                     changedSeconds: Int64(changed.tv_sec), changedNanos: Int64(changed.tv_nsec))
    }

    private struct DirectoryIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    private static func directoryIdentity(_ url: URL) throws -> DirectoryIdentity {
        var metadata = stat()
        guard url.path.withCString({ lstat($0, &metadata) }) == 0,
              (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw BatchCutoutProviderIssue.unsupportedFile
        }
        return .init(device: UInt64(truncatingIfNeeded: metadata.st_dev),
                     inode: UInt64(truncatingIfNeeded: metadata.st_ino))
    }

    private static func owns(_ directory: URL, root: URL, rootIdentity: DirectoryIdentity,
                             directoryIdentity identity: DirectoryIdentity) -> Bool {
        (try? directoryIdentity(root)) == rootIdentity &&
        (try? directoryIdentity(directory)) == identity
    }

    // Ordinary sequential replacement must not turn a pathname into
    // permission to destroy a different directory. This is not a concurrent
    // filesystem adversary guarantee or an authorization to use stale URLs.
    private static func retire(_ directory: URL, root: URL, rootIdentity: DirectoryIdentity,
                               directoryIdentity: DirectoryIdentity) {
        guard owns(directory, root: root, rootIdentity: rootIdentity,
                   directoryIdentity: directoryIdentity) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private static func requireDirectory(_ root: URL) throws {
        _ = try directoryIdentity(root)
    }

    /// Only call at new controller startup, when no live callback/lease from
    /// the former process exists. Do not follow a link or erase arbitrary
    /// user content if the dedicated root is malformed.
    public static func clearAbandoned(root: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return }
        try requireDirectory(root)
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard folders.count <= 8 else { throw BatchCutoutDiskIssue.quotaExceeded }
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.hasPrefix("provider-"), UUID(uuidString: String(name.dropFirst(9))) != nil else {
                throw BatchCutoutDiskIssue.unsafePath
            }
            try requireDirectory(folder)
            let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            guard files.count <= 1 else { throw BatchCutoutDiskIssue.unsafePath }
            for file in files {
                let v = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard file.lastPathComponent == "source.bin", v.isRegularFile == true, v.isSymbolicLink == false else {
                    throw BatchCutoutDiskIssue.unsafePath
                }
            }
        }
        for folder in folders { try fm.removeItem(at: folder) }
    }
}
