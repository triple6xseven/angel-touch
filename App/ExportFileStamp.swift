// SPDX-License-Identifier: MIT
import CryptoKit
import Darwin
import Foundation
import EditingCore

/// Local identity checks against ordinary replacement and in-place changes.
/// No source bytes enter the journal. This is a digest of file metadata.
struct ExportFileStamp: Sendable {
    let identity: Data
    let bytes: Int64

    static func info(_ url: URL) -> stat? {
        guard url.isFileURL, !url.path.utf8.contains(0) else { return nil }
        var result = stat()
        var path = url.path
        // A trailing slash can cause lstat to follow the last component.
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path.withCString({ Darwin.lstat($0, &result) }) == 0 else { return nil }
        return result
    }

    init(_ url: URL) throws {
        guard let value = Self.info(url),
              value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              value.st_nlink == 1, value.st_size >= 0 else { throw ExportIssue.result }
        bytes = Int64(value.st_size)
        let fields = [
            String(value.st_dev), String(value.st_ino), String(value.st_size),
            String(value.st_birthtimespec.tv_sec), String(value.st_birthtimespec.tv_nsec),
            String(value.st_mtimespec.tv_sec), String(value.st_mtimespec.tv_nsec),
            String(value.st_ctimespec.tv_sec), String(value.st_ctimespec.tv_nsec)
        ]
        identity = Data(SHA256.hash(data: Data(fields.joined(separator: "/").utf8)))
    }

    private struct Input: Sendable {
        let assetID: UUID
        let url: URL
        let isPicture: Bool
    }

    /// The editor owns the canonical original URL. The worker receives
    /// immutable URLs and scalar IDs rather than live editor state.
    @MainActor
    private static func inputs(_ snapshot: BackgroundExportSnapshot) throws -> [Input] {
        let used = Set(snapshot.project.clips.map(\.assetID))
        return try snapshot.project.assets.compactMap { asset in
            guard used.contains(asset.id) else { return nil }
            return Input(assetID: asset.id, url: try MediaPipeline.mediaURL(for: asset), isPicture: asset.kind == .image)
        }
    }

    /// The original cache validates every component below Application Support.
    /// Its one-tick range identifies the whole physical file, even for long
    /// media. Photo proxies consumed by the canonical renderer are pinned too.
    private static func fingerprint(_ assets: [Input]) throws -> Data {
        guard !assets.isEmpty else { throw ExportIssue.source }
        var digest = SHA256()
        for asset in assets {
            try Task.checkCancellation()
            let url = asset.url
            guard EvidenceCache.key(for: url, assetID: asset.assetID, startTicks: 0, durationTicks: 1) != nil,
                  let original = try? ExportFileStamp(url), original.bytes > 0 else { throw ExportIssue.source }
            digest.update(data: Data(asset.assetID.uuidString.utf8))
            digest.update(data: original.identity)
            if asset.isPicture {
                let proxy = url.deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("still.mov")
                guard let stamp = try? ExportFileStamp(proxy), stamp.bytes > 0 else { throw ExportIssue.source }
                digest.update(data: stamp.identity)
            }
        }
        return Data(digest.finalize())
    }

    /// Admission and final publication are synchronous with the existing
    /// editor lease. Repeated checks during preparation run on a worker.
    @MainActor
    static func capture(_ snapshot: BackgroundExportSnapshot) throws -> Data {
        try fingerprint(inputs(snapshot))
    }

    @MainActor
    static func verify(_ job: ExportJob) throws {
        guard try capture(job.snapshot) == job.sourceIdentity else { throw ExportIssue.source }
    }

    @MainActor
    static func verifyOffMain(_ job: ExportJob) async throws {
        let sources = try inputs(job.snapshot)
        let task = Task.detached(priority: .utility) { try fingerprint(sources) }
        let identity = try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: { task.cancel() })
        try Task.checkCancellation()
        guard identity == job.sourceIdentity else { throw ExportIssue.source }
    }
}
