// SPDX-License-Identifier: MIT
import Foundation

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
    case badPath, unsupported, limit, alpha, conflict, failedVerification
    public var errorDescription: String? {
        switch self {
        case .badPath: return "Choose a regular local file and a private destination."
        case .unsupported: return "This format or track configuration is not supported on this device."
        case .limit: return "The original exceeds this converter's bounded decode budget. No smaller copy was made."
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
    private init(directory: URL, file: URL) { self.directory=directory; self.file=file }

    public static func create(in parent: URL, filename: String) throws -> Self {
        guard parent.isFileURL, isSafeName(filename) else { throw MediaIOIssue.badPath }
        let p = parent.standardizedFileURL
        let info = try p.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw MediaIOIssue.badPath }
        let directory=p.appendingPathComponent(".angel-media-io-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        return .init(directory:directory,file:directory.appendingPathComponent(filename,isDirectory:false))
    }

    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.utf8.contains(0) && name.utf8.count <= 200
    }

    /// Logical byte length, not allocated disk blocks or complete media proof.
    public func verifiedBytes() throws -> Int64 {
        let d = try directory.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        let f = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard d.isDirectory == true,d.isSymbolicLink != true,f.isRegularFile == true,f.isSymbolicLink != true,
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

    public func discard() { try? FileManager.default.removeItem(at:directory) }
}
