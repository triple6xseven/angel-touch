import Foundation
import CryptoKit
import EditingCore

/// The fixed-order stream contains a bounded JSON manifest and raw originals.
/// No ZIP extraction, external paths, network, or unbounded in-memory media.
/// Digests detect corruption, not authenticity. Import creates new media IDs.
enum PortableDraftArchive {
    enum Issue: LocalizedError {
        case invalid, checksum, missingOriginal, changedOriginal, mediaMismatch
        var errorDescription: String? {
            switch self {
            case .invalid: return "This is not a valid Angel Touch project backup."
            case .checksum: return "Project backup is damaged or incomplete."
            case .missingOriginal: return "An original media file is missing."
            case .changedOriginal: return "An original changed during backup. Try again."
            case .mediaMismatch: return "Restored media does not match the saved project."
            }
        }
    }

    private struct Unpacked: Sendable {
        let manifest: PortableDraftManifest
        let folder: URL
        let files: [URL]
    }
    private static let chunkSize = 1024 * 1024
    private static let fm = FileManager.default

    private static func regularSize(_ url: URL) throws -> UInt64 {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, info.isRegularFile == true, info.isSymbolicLink != true,
              let count = info.fileSize, count > 0 else { throw Issue.missingOriginal }
        return UInt64(count)
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        guard count >= 0 else { throw Issue.invalid }
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            try Task.checkCancellation()
            guard let part = try handle.read(upToCount: count - result.count), !part.isEmpty
            else { throw Issue.checksum }
            result.append(part)
        }
        return result
    }

    /// The caller chooses the byte count from a validated manifest. Read and
    /// write one MiB at a time; don't retain media or allocate from file size.
    private static func transfer(_ count: UInt64, from input: FileHandle, to output: FileHandle) throws -> Data {
        var remaining = count
        var hash = SHA256()
        while remaining > 0 {
            try Task.checkCancellation()
            let data = try readExactly(Int(min(remaining, UInt64(chunkSize))), from: input)
            try output.write(contentsOf: data)
            hash.update(data: data)
            remaining -= UInt64(data.count)
        }
        return Data(hash.finalize())
    }

    private static func makeFolder(in root: URL, prefix: String) throws -> URL {
        let folder = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private static func writeArchive(project: Project, document: ProjectDocument? = nil, title: String, urls: [URL], root: URL) throws -> URL {
        try project.validate()
        guard project.assets.count == urls.count, urls.count <= PortableDraftManifest.maximumOriginals
        else { throw Issue.invalid }
        let originals = try zip(project.assets, urls).map { asset, url in
            PortableDraftManifest.Original(id: asset.id, byteCount: try regularSize(url))
        }
        let manifest: PortableDraftManifest
        if let document { manifest = try PortableDraftManifest(title: title, document: document, originals: originals) }
        else { manifest = try PortableDraftManifest(title: title, project: project, originals: originals) }
        let bytes = try manifest.encoded()
        let folder = try makeFolder(in: root, prefix: "Angel-Backup-")
        let path = folder.appendingPathComponent("Angel-Project.angeltouch")
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }
        try Data().write(to: path, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: path)
        defer { try? output.close() }
        try output.write(contentsOf: PortableDraftManifest.magic)
        var length = UInt32(bytes.count).bigEndian
        try output.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
        try output.write(contentsOf: bytes)
        try output.write(contentsOf: Data(SHA256.hash(data: bytes)))
        for (entry, url) in zip(originals, urls) {
            guard try regularSize(url) == entry.byteCount else { throw Issue.changedOriginal }
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            let digest = try transfer(entry.byteCount, from: input, to: output)
            guard (try input.read(upToCount: 1) ?? Data()).isEmpty,
                  try regularSize(url) == entry.byteCount else { throw Issue.changedOriginal }
            try output.write(contentsOf: digest)
        }
        try Task.checkCancellation()
        try output.synchronize()
        guard try regularSize(path) == manifest.archiveByteCount(manifestBytes: bytes.count)
        else { throw Issue.checksum }
        complete = true
        return path
    }

    private static func unpack(_ source: URL, root: URL) throws -> Unpacked {
        let total = try regularSize(source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard try readExactly(PortableDraftManifest.magic.count, from: input) == PortableDraftManifest.magic
        else { throw Issue.invalid }
        let length = try readExactly(4, from: input).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard length > 0, length <= UInt32(PortableDraftManifest.maximumManifestBytes) else { throw Issue.invalid }
        let bytes = try readExactly(Int(length), from: input)
        let digest = try readExactly(32, from: input)
        guard digest == Data(SHA256.hash(data: bytes)) else { throw Issue.checksum }
        let manifest = try PortableDraftManifest.decode(bytes)
        guard try manifest.archiveByteCount(manifestBytes: bytes.count) == total else { throw Issue.checksum }
        let folder = try makeFolder(in: root, prefix: "Angel-Restore-")
        var complete = false
        defer { if !complete { try? fm.removeItem(at: folder) } }
        var files: [URL] = []
        for (entry, asset) in zip(manifest.originals, manifest.project.assets) {
            try Task.checkCancellation()
            // Project.validate already restricts filename to a basename.
            // Every entry owns a separate UUID-named directory.
            let directory = folder.appendingPathComponent(entry.id.uuidString, isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let path = directory.appendingPathComponent(asset.filename)
            try Data().write(to: path, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: path)
            do {
                let actual = try transfer(entry.byteCount, from: input, to: output)
                try output.close()
                guard actual == (try readExactly(32, from: input)) else { throw Issue.checksum }
            } catch {
                try? output.close()
                throw error
            }
            files.append(path)
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw Issue.checksum }
        try Task.checkCancellation()
        complete = true
        return Unpacked(manifest: manifest, folder: folder, files: files)
    }

    private static func coordinatedUnpack(_ source: URL, root: URL) throws -> Unpacked {
        let scope = source.startAccessingSecurityScopedResource()
        defer { if scope { source.stopAccessingSecurityScopedResource() } }
        var coordinatorError: NSError?
        var result: Result<Unpacked, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinatorError) {
            url in result = Result { try unpack(url, root: root) }
        }
        if let coordinatorError {
            if case .success(let unpacked)? = result { try? fm.removeItem(at: unpacked.folder) }
            throw coordinatorError
        }
        if let result { return try result.get() }
        throw Issue.invalid
    }

    private static func worker<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { try body() }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    @MainActor static func create(project: Project, title: String, root: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        // Read only exact selected project media. The controlled path resolver
        // does not access other drafts or the photo library.
        let urls = try project.assets.map { try MediaPipeline.mediaURL(for: $0) }
        return try await worker { try writeArchive(project: project, title: title, urls: urls, root: root) }
    }

    @MainActor static func create(document: ProjectDocument, title: String,
                                  root: URL = FileManager.default.temporaryDirectory) async throws -> URL {
        try document.validate()
        let urls = try document.assets.map { try MediaPipeline.mediaURL(for: $0) }
        return try await worker {
            try writeArchive(project: document.activeProject, document: document, title: title, urls: urls, root: root)
        }
    }

    /// Hash all bytes before importing. New originals use the existing
    /// importer (real media probing and still proxy generation). Only publish
    /// a fresh draft after all sources and the prepared native graph succeed.
    @MainActor static func restore(_ source: URL, draftRoot: URL? = nil,
                                   tempRoot: URL = FileManager.default.temporaryDirectory) async throws -> String {
        let unpacked = try await worker { try coordinatedUnpack(source, root: tempRoot) }
        defer { try? fm.removeItem(at: unpacked.folder) }
        var imported: [MediaAsset] = []
        var published = false
        defer {
            if !published {
                for asset in imported { try? MediaPipeline.discardUncommittedImport(asset) }
            }
        }
        var mapping: [UUID: UUID] = [:]
        for (expected, path) in zip(unpacked.manifest.project.assets, unpacked.files) {
            try Task.checkCancellation()
            var observed = try await MediaPipeline.importFile(path)
            imported.append(observed)
            if expected.kind == .subjectMatte,observed.kind == .video {
                observed.kind = .subjectMatte
            }
            guard observed.kind == expected.kind,
                  (expected.kind == .image ? observed.durationTicks == 1800 : observed.durationTicks == expected.durationTicks)
            else { throw Issue.mediaMismatch }
            mapping[expected.id] = observed.id
            try fm.removeItem(at: path)
        }
        let id: String
        if unpacked.manifest.document != nil {
            let document = try unpacked.manifest.remappingDocument(mapping)
            for sequence in document.sequences {
                try Task.checkCancellation()
                let project = try document.project(sequenceID: sequence.id)
                if !project.clips.isEmpty { _ = try await MediaPipeline.prepare(project) }
            }
            try Task.checkCancellation()
            id = try WorkspaceProjects.publishImported(document, title: unpacked.manifest.title, root: draftRoot)
        } else {
            let project = try unpacked.manifest.remappingAssets(mapping)
            if !project.clips.isEmpty { _ = try await MediaPipeline.prepare(project) }
            try Task.checkCancellation()
            id = try WorkspaceProjects.publishImported(project, title: unpacked.manifest.title, root: draftRoot)
        }
        published = true
        return id
    }
}
