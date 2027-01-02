// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Synchronous, descriptor-relative operations for the three bounded tag
/// writers. A reader/writer is valid only inside the operation that created it.
enum MediaTagIO {
    private static let maximum = 2 * 1_024 * 1_024 * 1_024
    private static let block = 256 * 1_024
    private enum Failure: Error { case file, size, replaced, range }

    fileprivate struct Stamp: Equatable {
        let device, inode: UInt64
        let size, modified, modifiedNanos, changed, changedNanos: Int

        init(_ record: stat) throws {
            #if canImport(Darwin)
            let regular = record.st_mode & mode_t(Darwin.S_IFMT) == mode_t(Darwin.S_IFREG)
            let m = record.st_mtimespec, c = record.st_ctimespec
            #else
            let regular = record.st_mode & mode_t(Glibc.S_IFMT) == mode_t(Glibc.S_IFREG)
            let m = record.st_mtim, c = record.st_ctim
            #endif
            guard regular, record.st_nlink == 1, record.st_ino != 0,
                  let length = Int(exactly: record.st_size), (0...maximum).contains(length)
            else { throw Failure.file }
            device = UInt64(truncatingIfNeeded: record.st_dev)
            inode = UInt64(record.st_ino)
            size = length
            modified = Int(m.tv_sec)
            modifiedNanos = Int(m.tv_nsec)
            changed = Int(c.tv_sec)
            changedNanos = Int(c.tv_nsec)
        }

        init(descriptor: Int32) throws {
            var record = stat()
            guard fstat(descriptor, &record) == 0 else { throw Failure.file }
            try self.init(record)
        }
    }

    /// The sandbox may deny opening / on iOS. Begin at a system-owned root.
    /// No component supplied by a media filename may redirect a descriptor.
    fileprivate final class Location {
        let folder: Int32
        let name: String
        let url: URL

        init(_ url: URL) throws {
            guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
                  !url.hasDirectoryPath,
                  url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw Failure.file }
            var path = url.path
            #if canImport(Darwin)
            if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
            #endif
            let roots = [FileManager.default.temporaryDirectory] +
                FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            let trusted = roots.map { $0.resolvingSymlinksInPath().path }.first {
                path.hasPrefix($0 + "/")
            }
            let root = trusted ?? "/"
            let components = path.dropFirst(root.count).split(separator: "/").map(String.init)
            guard let last = components.last,
                  !components.contains("."), !components.contains("..")
            else { throw Failure.file }
            let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
            var fd = root.withCString { open($0, flags) }
            guard fd >= 0 else { throw Failure.file }
            for component in components.dropLast() {
                let next = component.withCString { openat(fd, $0, flags) }
                _ = close(fd)
                guard next >= 0 else { throw Failure.file }
                fd = next
            }
            folder = fd
            name = last
            self.url = url
        }

        deinit { _ = close(folder) }

        func stamp() throws -> Stamp {
            var row = stat()
            guard name.withCString({ fstatat(folder, $0, &row, AT_SYMLINK_NOFOLLOW) }) == 0
            else { throw Failure.file }
            return try Stamp(row)
        }

        func discard(ifSame identity: Stamp) {
            guard let current = try? stamp(),
                  current.device == identity.device, current.inode == identity.inode else { return }
            _ = name.withCString { unlinkat(folder, $0, 0) }
        }
    }

    final class Reader {
        fileprivate let descriptor: Int32
        fileprivate let stamp: Stamp
        fileprivate let location: Location
        fileprivate var active = true
        var count: Int { stamp.size }

        fileprivate init(_ descriptor: Int32, location: Location) throws {
            self.descriptor = descriptor
            self.location = location
            stamp = try Stamp(descriptor: descriptor)
            guard stamp.size > 0 else { throw Failure.size }
            try validate()
        }

        fileprivate func validate() throws {
            guard active, try Stamp(descriptor: descriptor) == stamp,
                  try location.stamp() == stamp, try Location(location.url).stamp() == stamp
            else { throw Failure.replaced }
        }

        private func check(_ offset: Int, _ length: Int) throws {
            guard active, offset >= 0, offset <= count, length >= 0, length <= count - offset
            else { throw Failure.range }
        }

        func bytes(at offset: Int, count length: Int) throws -> Data {
            try check(offset, length)
            guard length <= 32 * 1_024 * 1_024 else { throw Failure.size }
            try Task.checkCancellation()
            var result = Data(count: length)
            try result.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                try readExactly(at: offset, count: length, into: buffer)
            }
            return result
        }

        // A caller-owned scratch buffer is valid only for this synchronous
        // read. Never retain its pointer or compare an unread tail.
        private func readExactly(at offset: Int, count length: Int,
                                 into buffer: UnsafeMutableRawBufferPointer) throws {
            try check(offset, length)
            guard length <= buffer.count else { throw Failure.range }
            try Task.checkCancellation()
            var cursor = 0
            while cursor < length {
                try Task.checkCancellation()
                guard let base = buffer.baseAddress else { throw Failure.file }
                let n = pread(descriptor, base.advanced(by: cursor), min(block, length - cursor),
                              off_t(offset + cursor))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.file }
                cursor += n
            }
        }

        func copy(_ range: Range<Int>, to writer: Writer) throws {
            guard range.lowerBound >= 0, range.upperBound <= count else { throw Failure.range }
            guard !range.isEmpty else { return }
            var scratch = Data(count: min(block, range.count))
            var cursor = range.lowerBound
            try scratch.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                while cursor < range.upperBound {
                    let length = min(block, range.upperBound - cursor)
                    try readExactly(at: cursor, count: length, into: buffer)
                    try writer.appendBuffer(UnsafeRawBufferPointer(start: buffer.baseAddress, count: length))
                    cursor += length
                }
            }
        }

        func equals(_ range: Range<Int>, other: Reader, at offset: Int) throws -> Bool {
            guard range.lowerBound >= 0, range.upperBound <= count else { throw Failure.range }
            try other.check(offset, range.count)
            guard !range.isEmpty else { return true }
            let capacity = min(block, range.count)
            var lhs = Data(count: capacity), rhs = Data(count: capacity)
            return try lhs.withUnsafeMutableBytes { (left: UnsafeMutableRawBufferPointer) in
                try rhs.withUnsafeMutableBytes { (right: UnsafeMutableRawBufferPointer) in
                    var cursor = 0
                    while cursor < range.count {
                        let length = min(block, range.count - cursor)
                        try readExactly(at: range.lowerBound + cursor, count: length, into: left)
                        try other.readExactly(at: offset + cursor, count: length, into: right)
                        guard let leftBase = left.baseAddress, let rightBase = right.baseAddress else {
                            throw Failure.file
                        }
                        // Compare exactly the freshly read prefix, including
                        // the final partial block, without reallocation.
                        if memcmp(leftBase, rightBase, length) != 0 { return false }
                        cursor += length
                    }
                    return true
                }
            }
        }

    }

    final class Writer {
        private let descriptor: Int32
        fileprivate var active = true
        private(set) var count = 0
        fileprivate init(_ descriptor: Int32) { self.descriptor = descriptor }

        func append(_ bytes: Data) throws {
            try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                try appendBuffer(buffer)
            }
        }

        fileprivate func appendBuffer(_ buffer: UnsafeRawBufferPointer) throws {
            guard active, buffer.count <= maximum - count else { throw Failure.size }
            var cursor = 0
            while cursor < buffer.count {
                try Task.checkCancellation()
                guard let base = buffer.baseAddress else { throw Failure.file }
                let n = pwrite(descriptor, base.advanced(by: cursor), min(block, buffer.count - cursor),
                               off_t(count))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.file }
                cursor += n
                count += n
            }
        }

    }

    static func read<T>(_ url: URL, _ body: (Reader) throws -> T) throws -> T {
        try Task.checkCancellation()
        let location = try Location(url)
        let initial = try location.stamp()
        let fd = location.name.withCString {
            openat(location.folder, $0, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { throw Failure.file }
        defer { _ = close(fd) }
        let reader = try Reader(fd, location: location)
        defer { reader.active = false }
        guard reader.stamp == initial else { throw Failure.replaced }
        let value = try body(reader)
        try reader.validate()
        return value
    }

    static func write(to url: URL, source: Reader, body: (Writer) throws -> Void,
                      verify: (Reader) throws -> Void) throws {
        try Task.checkCancellation()
        try source.validate()
        let location = try Location(url)
        let flags = O_RDWR | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC
        let fd = location.name.withCString { openat(location.folder, $0, flags, mode_t(0o600)) }
        guard fd >= 0 else { throw Failure.file }
        defer { _ = close(fd) }
        let identity = try Stamp(descriptor: fd)
        var published = false
        defer { if !published { location.discard(ifSame: identity) } }
        let writer = Writer(fd)
        defer { writer.active = false }
        try body(writer)
        writer.active = false
        try Task.checkCancellation()
        guard writer.count > 0, fsync(fd) == 0 else { throw Failure.file }
        let reader = try Reader(fd, location: location)
        defer { reader.active = false }
        guard reader.count == writer.count else { throw Failure.replaced }
        try verify(reader)
        try Task.checkCancellation()
        try source.validate()
        try reader.validate()
        published = true
    }
}
