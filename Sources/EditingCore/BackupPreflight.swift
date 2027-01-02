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

        public var byteCount: UInt64? {
            if case .bytes(let count) = self { return count }
            return nil
        }

        public var issue: Issue? {
            switch self {
            case .missing: .missing
            case .unsafe: .unsafe
            case .unknown: .unknown
            case .bytes(0): .empty
            case .bytes: nil
            }
        }
    }

    public enum Issue: String, Sendable, Hashable, CaseIterable {
        case invalidProject, invalidTitle, originalCount, payload, manifest
        case missing, empty, unsafe, unknown, encoding
    }

    /// One row per imported original, even when multiple clips use it.
    /// The one-based position distinguishes equal basenames without exposing paths.
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let position: Int
        public let filename: String
        public let clipCount: Int
        public let measurement: Original
    }

    public enum Filter: String, CaseIterable, Sendable { case all, unverified, unused }
    public enum Order: String, CaseIterable, Sendable { case largest, mostClips, name }

    public let originalCount: Int
    public private(set) var items: [Item] = []
    public private(set) var unusedOriginals: Int?
    public private(set) var unresolvedOriginals = 0
    public private(set) var payloadBytes: UInt64?
    public private(set) var manifestBytes: Int?
    public private(set) var archiveBytes: UInt64?
    public private(set) var issues: Set<Issue> = []
    public var fitsFormat: Bool { issues.isEmpty && archiveBytes != nil }

    /// Only filter and reorder the snapshot. Browsing never repeats a metadata lookup.
    public func matchingOriginals(_ query: String = "", filter: Filter = .all,
                                  order: Order = .largest) -> [Item] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = UInt64(term)
        return items.filter { item in
            switch filter {
            case .unverified where item.measurement.issue == nil: return false
            case .unused where item.clipCount != 0: return false
            default: break
            }
            if let number, item.measurement.byteCount == number || UInt64(item.clipCount) == number { return true }
            return term.isEmpty || item.filename.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }.sorted { lhs, rhs in
            switch order {
            case .largest:
                // A missing measurement belongs after every known size, including zero.
                switch (lhs.measurement.byteCount, rhs.measurement.byteCount) {
                case let (a?, b?) where a != b: return a > b
                case (_?, nil): return true
                case (nil, _?): return false
                default: break
                }
            case .mostClips:
                if lhs.clipCount != rhs.clipCount { return lhs.clipCount > rhs.clipCount }
            case .name:
                let comparison = lhs.filename.localizedStandardCompare(rhs.filename)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            }
            return lhs.position < rhs.position
        }
    }

    /// The app's file resolver creates directories. Use the same layout under
    /// the system-supplied support directory without creating or opening media.
    public static func inspect(project: Project, title: String) async throws -> Self {
        let task = Task.detached(priority: .utility) {
            lazy var root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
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

    public static func usesLegacyManifest(_ document: ProjectDocument) -> Bool {
        document.sequences.count == 1 && document.activeSequenceID == ProjectDocument.legacySequenceID &&
            document.sequences.first?.title == "Sequence 1"
    }

    public static func inspect(document: ProjectDocument, title: String) async throws -> Self {
        let task=Task.detached(priority:.utility) {
            lazy var root=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first
            return try evaluate(document:document,title:title){asset in
                guard let root else{return .unknown}
                return observe(asset,support:root)
            }
        }
        return try await withTaskCancellationHandler {
            let result=try await task.value
            try Task.checkCancellation()
            return result
        } onCancel:{task.cancel()}
    }

    /// Synchronous for deterministic fixtures. Production UI calls inspect.
    public static func evaluate(project: Project, title: String,
                                measure: (MediaAsset) throws -> Original) throws -> Self {
        try evaluate(assets:project.assets,clips:project.clips,valid:(try? project.validate()) != nil,
                     title:title,manifest:{try PortableDraftManifest(title:title,project:project,originals:$0)},
                     measure:measure)
    }

    /// Count each shared original once and every reference in every sequence.
    /// Match the exact archive writer's legacy-versus-document decision.
    public static func evaluate(document:ProjectDocument,title:String,
                                measure:(MediaAsset)throws->Original)throws->Self {
        // Walk the shared document's immutable sequence arrays in place.
        // Do not allocate a second contiguous array of every clip.
        try evaluate(assets:document.assets,clips:document.sequences.lazy.flatMap(\.clips),
                     valid:(try? document.validate()) != nil,title:title,
                     manifest:{entries in
                         if usesLegacyManifest(document){return try PortableDraftManifest(title:title,project:document.activeProject,originals:entries)}
                         return try PortableDraftManifest(title:title,document:document,originals:entries)
                     },measure:measure)
    }

    // Collection (not a single-pass Sequence): the same immutable view is
    // visited once for counts and again for the exact manifest size guard.
    private static func evaluate<Clips: Collection>(assets:[MediaAsset],clips:Clips,valid:Bool,title:String,
                                 manifest:([PortableDraftManifest.Original])throws->PortableDraftManifest,
                                 measure:(MediaAsset)throws->Original)throws->Self where Clips.Element == Clip {
        try Task.checkCancellation()
        var report=Self(originalCount:assets.count)
        guard valid,assets.allSatisfy({isBasename($0.filename)}) else{
            report.issues.insert(.invalidProject)
            if !acceptsTitle(title){report.issues.insert(.invalidTitle)}
            return report
        }
        try Task.checkCancellation()
        var clipCounts: [UUID: Int] = [:]
        for (index, clip) in clips.enumerated() {
            if index.isMultiple(of: 256) { try Task.checkCancellation() }
            clipCounts[clip.assetID,default:0]+=1
            if let matte=clip.subjectMatte{clipCounts[matte.assetID,default:0]+=1}
        }
        report.unusedOriginals = assets.count - clipCounts.count
        if assets.count > PortableDraftManifest.maximumOriginals { report.issues.insert(.originalCount) }
        if !acceptsTitle(title) { report.issues.insert(.invalidTitle) }
        guard report.issues.isEmpty else { return report }

        var entries: [PortableDraftManifest.Original] = []
        entries.reserveCapacity(assets.count)
        report.items.reserveCapacity(assets.count)
        var total: UInt64 = 0
        var overflow = false
        for (index, asset) in assets.enumerated() {
            try Task.checkCancellation()
            let result: Original
            do { result = try measure(asset) }
            catch is CancellationError { throw CancellationError() }
            catch { result = .unknown }
            report.items.append(Item(id: asset.id, position: index + 1, filename: asset.filename,
                                     clipCount: clipCounts[asset.id, default: 0], measurement: result))
            if let issue = result.issue {
                report.issues.insert(issue)
            } else if let count = result.byteCount {
                entries.append(.init(id: asset.id, byteCount: count))
                let (next, failed) = total.addingReportingOverflow(count)
                overflow = overflow || failed
                total = next
            }
        }
        try Task.checkCancellation()
        report.unresolvedOriginals = assets.count - entries.count
        if report.unresolvedOriginals == 0 && !overflow { report.payloadBytes = total }
        if overflow || total > PortableDraftManifest.maximumPayloadBytes { report.issues.insert(.payload) }
        guard report.issues.isEmpty else { return report }

        try Task.checkCancellation()
        let manifest = try manifest(entries)
        do {
            // Validate individual component sizes first. If their JSON alone
            // exceeds the cap there is no need to allocate the full envelope.
            let encoder = JSONEncoder()
            var remaining = PortableDraftManifest.maximumManifestBytes
            for asset in assets {
                try Task.checkCancellation()
                remaining -= (try encoder.encode(asset).count)
                if remaining < 0 { report.issues.insert(.manifest); return report }
            }
            for clip in clips {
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

    private static func isBasename(_ leaf: String) -> Bool {
        !leaf.isEmpty && leaf != "." && leaf != ".." &&
            !leaf.utf8.contains(where: { $0 == 0 || $0 == 47 || $0 == 92 })
    }

    /// The only trusted prefix is the OS-supplied Application Support root.
    /// Each project-controlled component is a single basename relative to an
    /// already open directory. Metadata is never read through a symbolic link.
    static func observe(_ asset: MediaAsset, support: URL) -> Original {
        #if canImport(Darwin) || canImport(Glibc)
        let leaf = asset.filename
        guard support.isFileURL, support.path.hasPrefix("/"), !support.path.utf8.contains(0),
              isBasename(leaf) else { return .unsafe }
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
