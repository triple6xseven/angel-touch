// SPDX-License-Identifier: MIT
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Read-only, advisory results for a single immutable draft. A nil byte
/// count means that measurement was skipped, failed or was unrepresentable.
public struct BackupPreflight: Sendable, Equatable {
    public enum Original: Sendable, Equatable {
        case bytes(UInt64), missing, unsafe, unknown
    }

    public enum Issue: String, Sendable, Hashable, CaseIterable {
        case invalidProject, invalidTitle, originalCount, payload, manifest
        case missing, empty, unsafe, unknown, encoding
    }

    public let originalCount: Int
    public private(set) var unusedOriginals: Int?
    public private(set) var unresolvedOriginals = 0
    public private(set) var payloadBytes: UInt64?
    public private(set) var manifestBytes: Int?
    public private(set) var archiveBytes: UInt64?
    public private(set) var issues: Set<Issue> = []
    public var fitsFormat: Bool { issues.isEmpty && archiveBytes != nil }

    /// The app's file resolver creates directories. Use the same layout under
    /// the system-supplied support directory without creating or opening media.
    public static func inspect(project: Project, title: String) async throws -> Self {
        let task = Task.detached(priority: .utility) {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            return try evaluate(project: project, title: title) { asset in
                guard let root else { return .unknown }
                return observe(asset, support: root)
            }
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    /// Synchronous for deterministic fixtures. Production UI calls inspect.
    public static func evaluate(project: Project, title: String,
                                measure: (MediaAsset) throws -> Original) throws -> Self {
        try Task.checkCancellation()
        var report = Self(originalCount: project.assets.count)
        guard (try? project.validate()) != nil else {
            report.issues.insert(.invalidProject)
            if !acceptsTitle(title) { report.issues.insert(.invalidTitle) }
            return report
        }
        try Task.checkCancellation()
        let used = Set(project.clips.lazy.map(\.assetID))
        report.unusedOriginals = project.assets.count - used.count
        if project.assets.count > PortableDraftManifest.maximumOriginals { report.issues.insert(.originalCount) }
        if !acceptsTitle(title) { report.issues.insert(.invalidTitle) }
        guard report.issues.isEmpty else { return report }

        var entries: [PortableDraftManifest.Original] = []
        entries.reserveCapacity(project.assets.count)
        var total: UInt64 = 0
        var overflow = false
        for asset in project.assets {
            try Task.checkCancellation()
            let result: Original
            do { result = try measure(asset) }
            catch is CancellationError { throw CancellationError() }
            catch { result = .unknown }
            switch result {
            case .missing: report.issues.insert(.missing)
            case .unsafe: report.issues.insert(.unsafe)
            case .unknown: report.issues.insert(.unknown)
            case .bytes(0): report.issues.insert(.empty)
            case .bytes(let count):
                entries.append(.init(id: asset.id, byteCount: count))
                let (next, failed) = total.addingReportingOverflow(count)
                overflow = overflow || failed
                total = next
            }
        }
        try Task.checkCancellation()
        report.unresolvedOriginals = project.assets.count - entries.count
        if report.unresolvedOriginals == 0 && !overflow { report.payloadBytes = total }
        if overflow || total > PortableDraftManifest.maximumPayloadBytes { report.issues.insert(.payload) }
        guard report.issues.isEmpty else { return report }

        try Task.checkCancellation()
        let manifest = try PortableDraftManifest(title: title, project: project, originals: entries)
        do {
            // Validate individual component sizes first. If their JSON alone
            // exceeds the cap there is no need to allocate the full envelope.
            let encoder = JSONEncoder()
            var remaining = PortableDraftManifest.maximumManifestBytes
            for asset in project.assets {
                try Task.checkCancellation()
                remaining -= (try encoder.encode(asset).count)
                if remaining < 0 { report.issues.insert(.manifest); return report }
            }
            for clip in project.clips {
                try Task.checkCancellation()
                remaining -= (try encoder.encode(clip).count)
                if remaining < 0 { report.issues.insert(.manifest); return report }
            }
            try Task.checkCancellation()
            // Same Codable value and default encoder as PortableDraftManifest.encoded().
            // Measuring before its size guard also reports small overruns exactly.
            let length = try encoder.encode(manifest).count
            report.manifestBytes = length
            guard length <= PortableDraftManifest.maximumManifestBytes else {
                report.issues.insert(.manifest)
                return report
            }
            report.archiveBytes = try manifest.archiveByteCount(manifestBytes: length)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            report.issues.insert(.encoding)
        }
        try Task.checkCancellation()
        return report
    }

    private static func acceptsTitle(_ title: String) -> Bool {
        (try? PortableDraftManifest(title: title, project: Project(), originals: [])) != nil
    }

    /// The only trusted prefix is the OS-supplied Application Support root.
    /// Each project-controlled component is a single basename relative to an
    /// already open directory. Metadata is never read through a symbolic link.
    static func observe(_ asset: MediaAsset, support: URL) -> Original {
        #if canImport(Darwin) || canImport(Glibc)
        let leaf = asset.filename
        guard support.isFileURL, support.path.hasPrefix("/"), !support.path.utf8.contains(0),
              !leaf.isEmpty, leaf != ".", leaf != "..",
              !leaf.utf8.contains(where: { $0 == 0 || $0 == 47 || $0 == 92 }) else { return .unsafe }
        func classify(_ code: Int32) -> Original {
            switch code {
            case ENOENT: return .missing
            case ELOOP, ENOTDIR: return .unsafe
            default: return .unknown
            }
        }
        let flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
        var fd = support.path.withCString { open($0, flags) }
        guard fd >= 0 else { return classify(errno) }
        defer { _ = close(fd) }
        for component in ["ZXC-Media", asset.id.uuidString, "original"] {
            let child = component.withCString { openat(fd, $0, flags) }
            guard child >= 0 else { return classify(errno) }
            _ = close(fd)
            fd = child
        }
        var statBuffer = stat()
        guard leaf.withCString({ fstatat(fd, $0, &statBuffer, AT_SYMLINK_NOFOLLOW) }) == 0
        else { return classify(errno) }
        #if canImport(Darwin)
        guard statBuffer.st_mode & mode_t(Darwin.S_IFMT) == mode_t(Darwin.S_IFREG) else { return .unsafe }
        #else
        guard statBuffer.st_mode & mode_t(Glibc.S_IFMT) == mode_t(Glibc.S_IFREG) else { return .unsafe }
        #endif
        guard let size = UInt64(exactly: statBuffer.st_size) else { return .unknown }
        return .bytes(size)
        #else
        return .unknown
        #endif
    }
}
