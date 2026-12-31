// SPDX-License-Identifier: MIT
import Foundation
import Darwin
import EditingCore

/// Pin both inputs while AVFoundation opens them by URL. Reject links and
/// unexpected inode, timestamp, size, mode or source digest changes.
struct SoundConversionFile {
    private typealias Issue = SoundConversionPlan.Issue
    private let file: FileHandle
    private let identity: stat
    private let issue: Issue
    let url: URL
    var bytes: Int64 { identity.st_size }

    init(_ url: URL, failure: SoundConversionPlan.Issue) throws {
        guard SoundShelfStorage.local(url) else { throw failure }
        let path = url.path
        let actual = url.resolvingSymlinksInPath().path
        guard actual == path || ((path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) && "/private" + path == actual)
        else { throw failure }
        var original = stat()
        guard Darwin.lstat(path, &original) == 0, SoundShelfStorage.regular(original), original.st_size > 0,
              let info = try? url.resourceValues(forKeys: [.isUbiquitousItemKey]), info.isUbiquitousItem != true
        else { throw failure }
        guard original.st_size <= SoundConversionPlan.maximumFileBytes else { throw Issue.tooLarge }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw failure }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        identity = original
        issue = failure
        self.url = url
        try check()
    }

    func check() throws {
        var opened = stat(), current = stat()
        guard Darwin.fstat(file.fileDescriptor, &opened) == 0, Darwin.lstat(url.path, &current) == 0,
              SoundShelfStorage.regular(current), SoundShelfStorage.regular(opened),
              SoundShelfStorage.same(current, opened), SoundShelfStorage.same(opened, identity),
              opened.st_ctimespec.tv_sec == identity.st_ctimespec.tv_sec,
              opened.st_ctimespec.tv_nsec == identity.st_ctimespec.tv_nsec else { throw issue }
    }

    func checkSource(_ item: SoundShelf.Item) throws {
        guard url.lastPathComponent == item.filename, url.deletingLastPathComponent().lastPathComponent == item.id.uuidString,
              item.bytes == bytes else { throw Issue.invalidSource }
        do {
            guard try SoundShelfStorage.hash(file, size: bytes) == item.digest else { throw Issue.invalidSource }
        } catch {
            try Task.checkCancellation()
            throw Issue.invalidSource
        }
        try check()
    }
}

/// Only a fresh filename inside a private AudioShareDirectory is eligible.
/// The native encoder never sees that filename. An exclusive rename publishes
/// the verified copy without replacing an item created during conversion.
struct SoundConversionDestination {
    private typealias Issue = SoundConversionPlan.Issue
    private let folder: FileHandle
    private let url: URL

    init(_ url: URL, format: SoundConversionPlan.Format) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let prefix = "Angel-Audio-"
        guard SoundShelfStorage.local(url), url.pathExtension.lowercased() == format.fileExtension,
              !url.hasDirectoryPath, directory.appendingPathComponent(url.lastPathComponent).path == url.path,
              directory.deletingLastPathComponent().path == temporary.path,
              directory.lastPathComponent.hasPrefix(prefix),
              UUID(uuidString: String(directory.lastPathComponent.dropFirst(prefix.count))) != nil
        else { throw Issue.writeFailed }
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Issue.writeFailed }
        folder = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.url = url
        try check()
    }

    private func check() throws {
        let fd = folder.fileDescriptor
        var opened = stat(), current = stat(), previous = stat()
        guard Darwin.fstat(fd, &opened) == 0, Darwin.lstat(url.deletingLastPathComponent().path, &current) == 0,
              current.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              current.st_dev == opened.st_dev, current.st_ino == opened.st_ino,
              Darwin.fstatat(fd, url.lastPathComponent, &previous, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT
        else { throw Issue.writeFailed }
    }

    func publish(_ stage: SoundConversionFile, owner: AudioShareDirectory) throws {
        try check()
        guard stage.url.deletingLastPathComponent().path == owner.url.path, owner.matches
        else { throw Issue.writeFailed }
        let source = Darwin.open(owner.url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard source >= 0 else { throw Issue.writeFailed }
        defer { Darwin.close(source) }
        var pinned = stat(), current = stat()
        guard Darwin.fstat(source, &pinned) == 0, Darwin.lstat(owner.url.path, &current) == 0,
              pinned.st_ino == current.st_ino, pinned.st_dev == current.st_dev, owner.matches
        else { throw Issue.writeFailed }
        try stage.check()
        try Task.checkCancellation()
        guard Darwin.renameatx_np(source, stage.url.lastPathComponent, folder.fileDescriptor, url.lastPathComponent,
                                  UInt32(RENAME_EXCL)) == 0 else { throw Issue.writeFailed }
    }
}
