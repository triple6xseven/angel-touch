// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Standalone source conversion is not an edit or timeline export. Choices
/// are explicit; the native adapter must qualify capability and read back output.
public enum MediaIOImageFormat: String, CaseIterable, Hashable, Sendable {
    case jpeg, png, heic, tiff
    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
    public var admitsAlpha: Bool { self == .png || self == .tiff }
}
public enum MediaIOVideoContainer: String, CaseIterable, Hashable, Sendable { case mov, mp4, m4v }
public enum MediaIOVideoMode: String, CaseIterable, Hashable, Sendable { case remux, h264, hevc }
public enum MediaIOAlphaPolicy: String, CaseIterable, Hashable, Sendable { case preserve, flattenWhite }

public enum MediaIOIssue: LocalizedError, Equatable, Sendable {
    case badPath, unsupported, limit, storageLimit, alpha, conflict, failedVerification
    public var errorDescription: String? {
        switch self {
        case .badPath: return "Choose a regular local file and a private destination."
        case .unsupported: return "This format or track configuration is not supported on this device."
        case .limit: return "The original exceeds this converter's bounded decode budget. No smaller copy was made."
        case .storageLimit: return "The input could not be staged within the available storage budget."
        case .alpha: return "This format cannot preserve transparency. Choose PNG/TIFF or explicitly flatten on white."
        case .conflict: return "A file with that name already exists. It was not overwritten."
        case .failedVerification: return "The converted media did not pass readback validation. No file was published."
        }
    }
}

/// A container/codec match alone cannot establish that audio shape survived.
/// The initial converter qualifies only a stable mono or stereo track. A
/// changing, missing or multichannel description is not silently downmixed.
public enum MediaIOAudioShape {
    public static func admittedChannels(_ descriptions:[Int]) -> Int? {
        if descriptions.isEmpty { return 0 }
        guard let count=descriptions.first,(1...2).contains(count),descriptions.allSatisfy({$0==count}) else{return nil}
        return count
    }
    public static func preserves(source:Int,output:Int)->Bool {
        (0...2).contains(source) && source==output
    }
}

/// Registration before exclusive same-volume publication. The staged inode
/// becomes the result inode. Keep parent identity as well, so a deleted or
/// replaced workspace cannot be confused with a legitimately absent output.
/// The app owns the private directory and serializes all mutation; this is not
/// an arbitrary shared-directory race protection contract.
public struct MediaIOOwnedOutput: Sendable {
    public enum Release: Equatable, Sendable { case removed, alreadyAbsent }
    private struct Identity: Equatable, Sendable {
        let device:UInt64
        let inode:UInt64
        init(_ value:stat) {device=UInt64(truncatingIfNeeded:value.st_dev);inode=UInt64(truncatingIfNeeded:value.st_ino)}
    }
    public let url:URL
    private let parent:Identity
    private let file:Identity
    private static func regular(_ value:stat)->Bool { (value.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) }
    private static func failure(_ code:Int32)->NSError {NSError(domain:NSPOSIXErrorDomain,code:Int(code))}
    private static func parentFD(_ url:URL)throws->Int32 {
        let fd=url.withUnsafeFileSystemRepresentation{path -> Int32 in
            guard let path else{return -1};return open(path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW)
        }
        guard fd>=0 else{throw failure(errno)};return fd
    }
    public init(staged:URL,destination:URL)throws {
        guard staged.isFileURL,destination.isFileURL,MediaIOOwnedStage.isSafeName(destination.lastPathComponent) else{throw MediaIOIssue.badPath}
        var source=stat(),directory=stat()
        let status=staged.withUnsafeFileSystemRepresentation{path -> Int32 in guard let path else{return -1};return lstat(path,&source)}
        guard status==0,Self.regular(source),source.st_size>0 else{throw MediaIOIssue.badPath}
        let fd=try Self.parentFD(destination.deletingLastPathComponent());defer{_ = close(fd)}
        guard fstat(fd,&directory)==0,source.st_dev==directory.st_dev else{throw MediaIOIssue.badPath}
        url=destination;parent=Identity(directory);file=Identity(source)
    }
    private func checkedParent()throws->Int32 {
        let fd=try Self.parentFD(url.deletingLastPathComponent());var directory=stat()
        guard fstat(fd,&directory)==0,Identity(directory)==parent else{_ = close(fd);throw MediaIOIssue.badPath}
        return fd
    }
    private func present(_ fd:Int32)throws->Bool {
        var value=stat()
        let rc=url.lastPathComponent.withCString{fstatat(fd,$0,&value,AT_SYMLINK_NOFOLLOW)}
        if rc != 0 {let reason=errno;if reason==ENOENT{return false};throw Self.failure(reason)}
        guard Self.regular(value),Identity(value)==file else{throw MediaIOIssue.failedVerification}
        return true
    }
    public func isPresent()throws->Bool {
        let fd=try checkedParent();defer{_ = close(fd)};return try present(fd)
    }
    /// Call only after all sharing/worker leases end. Never delete an
    /// unexpected replacement; a specific ENOENT is different from denial.
    public func release()throws->Release {
        let fd=try checkedParent();defer{_ = close(fd)}
        guard try present(fd) else{return .alreadyAbsent}
        let rc=url.lastPathComponent.withCString{unlinkat(fd,$0,0)}
        if rc==0{return .removed}
        let reason=errno
        if reason==ENOENT,try !present(fd){return .alreadyAbsent}
        throw Self.failure(reason)
    }
}

/// Single-result workspace admission. A native share owns a token until its
/// completion callback, so neither another conversion nor cleanup can remove
/// the result while the recipient is still operating on it. No disk I/O here;
/// the caller acknowledges discard only after its owned file is removed.
public struct MediaIOResultOwnership: Equatable, Sendable {
    private enum Phase: Equatable, Sendable { case idle, working, retained, sharing(UUID) }
    private var phase: Phase = .idle
    public private(set) var closed = false
    public init() {}
    public var canStart: Bool { !closed && phase == .idle }
    public var busy: Bool { phase == .working }
    public var canDiscard: Bool { !closed && phase == .retained }
    public var sharing: Bool { if case .sharing = phase { return true }; return false }
    public var mayCleanup: Bool { closed && !busy && !sharing }

    @discardableResult public mutating func beginWork() -> Bool {
        guard canStart else { return false }
        phase = .working; return true
    }
    @discardableResult public mutating func finishWork(published: Bool) -> Bool {
        guard busy else { return false }
        phase = published ? .retained : .idle; return true
    }
    @discardableResult public mutating func acknowledgeDiscard() -> Bool {
        guard canDiscard else { return false }
        phase = .idle; return true
    }
    @discardableResult public mutating func beginShare(token: UUID) -> Bool {
        guard canDiscard else { return false }
        phase = .sharing(token); return true
    }
    @discardableResult public mutating func finishShare(token: UUID) -> Bool {
        guard phase == .sharing(token) else { return false }
        phase = .retained; return true
    }
    public mutating func close() { closed = true }
}

public struct MediaIOPhotoDimensions: Equatable, Sendable {
    public static let maximumPixels: Int = 24_000_000
    public static let maximumSide: Int = 8192
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int, orientation: Int = 1) throws {
        guard width > 0, height > 0, (1...8).contains(orientation) else { throw MediaIOIssue.failedVerification }
        let count = width.multipliedReportingOverflow(by:height)
        guard !count.overflow, count.partialValue <= Self.maximumPixels,
              max(width,height) <= Self.maximumSide else { throw MediaIOIssue.limit }
        self.width = orientation >= 5 ? height : width
        self.height = orientation >= 5 ? width : height
    }
}

/// One private UUID directory owned by the caller. A complete staged regular
/// file is published with an exclusive hard link: the destination never
/// replaces an existing item and same-volume publication does not copy bytes.
/// No cross-volume silent copy fallback. A provider URL is NEVER promoted; it
/// must first be copied into an explicitly owned stage. The caller serializes
/// use and discards only this UUID directory on every exit.
public struct MediaIOOwnedStage: Sendable {
    public let directory: URL
    public let file: URL
    private struct DirectoryIdentity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        init(_ value: stat) {
            device = UInt64(truncatingIfNeeded: value.st_dev)
            inode = UInt64(truncatingIfNeeded: value.st_ino)
        }
    }
    private let parentIdentity: DirectoryIdentity
    private let stageIdentity: DirectoryIdentity
    private init(directory: URL, file: URL, parent: DirectoryIdentity, stage: DirectoryIdentity) {
        self.directory = directory; self.file = file
        parentIdentity = parent; stageIdentity = stage
    }

    private static func identity(of url: URL) throws -> DirectoryIdentity? {
        var info = stat()
        let rc = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }; return lstat(path, &info)
        }
        if rc != 0 {
            let reason = errno
            if reason == ENOENT { return nil }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(reason))
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { throw MediaIOIssue.badPath }
        return DirectoryIdentity(info)
    }

    /// Detect a sequential replacement of the registered workspace or stage.
    /// Callers still serialize all mutations; this isn't an adversarial race lock.
    private func checkedStage() throws -> Bool {
        guard try Self.identity(of: directory.deletingLastPathComponent()) == parentIdentity else {
            throw MediaIOIssue.badPath
        }
        guard let current = try Self.identity(of: directory) else { return false }
        guard current == stageIdentity else { throw MediaIOIssue.failedVerification }
        return true
    }

    public static func create(in parent: URL, filename: String) throws -> Self {
        guard parent.isFileURL, isSafeName(filename) else { throw MediaIOIssue.badPath }
        let p = parent.standardizedFileURL
        guard let parentIdentity = try identity(of: p) else { throw MediaIOIssue.badPath }
        let directory=p.appendingPathComponent(".angel-media-io-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        guard try identity(of: p) == parentIdentity, let stageIdentity = try identity(of: directory) else {
            throw MediaIOIssue.failedVerification
        }
        return .init(directory:directory,file:directory.appendingPathComponent(filename,isDirectory:false),
                     parent:parentIdentity,stage:stageIdentity)
    }

    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0) && name.utf8.count <= 200
    }

    /// Logical byte length, not allocated disk blocks or complete media proof.
    public func verifiedBytes() throws -> Int64 {
        guard try checkedStage() else { throw MediaIOIssue.badPath }
        let f = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard f.isRegularFile == true,f.isSymbolicLink != true,
              let bytes=f.fileSize,bytes>0 else { throw MediaIOIssue.badPath }
        return Int64(bytes)
    }

    /// The caller guarantees destination is in its own local storage. Linking
    /// fails closed on unsupported filesystems or EXDEV; no user source deleted.
    @discardableResult public func publish(to destination: URL) throws -> Int64 {
        try Task.checkCancellation()
        guard destination.isFileURL,Self.isSafeName(destination.lastPathComponent),
              destination.standardizedFileURL != file.standardizedFileURL,
              destination.deletingLastPathComponent().standardizedFileURL != directory.standardizedFileURL else { throw MediaIOIssue.badPath }
        let parent=try destination.deletingLastPathComponent().resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard parent.isDirectory == true,parent.isSymbolicLink != true else { throw MediaIOIssue.badPath }
        let bytes=try verifiedBytes()
        try Task.checkCancellation()
        do { try FileManager.default.linkItem(at:file,to:destination) }
        catch {
            // File existence is explanatory only; the exclusive link itself
            // is the authority, including if another writer races preflight.
            if FileManager.default.fileExists(atPath:destination.path) { throw MediaIOIssue.conflict }
            throw error
        }
        return bytes
    }

    /// Strict retirement for transaction callers. The stage directory is
    /// private and app-owned; nobody else may mutate it during retirement.
    public func discardChecked() throws {
        guard try checkedStage() else { return }
        try FileManager.default.removeItem(at:directory)
    }
    public func discard() { try? discardChecked() }
}
