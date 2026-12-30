import Foundation
import Darwin
import EditingCore

/// A draft is a project document, not a second media copy. Existing installations
/// keep their original project.json; newly created drafts have stable UUID names.
struct WorkspaceDraft: Identifiable {
    let id: String
    let title: String
    let clipCount: Int?
    let modified: Date
    let durationTicks: Int64
    let cover: Cover?
    let documentBytes: Int64?
    /// Small references only: don't retain caption data from every draft.
    let mediaReferences: [MediaAsset]

    struct Cover {
        let asset: MediaAsset
        let tick: Int64
    }

    /// Use the first visible clip rather than the first imported asset, which
    /// might be audio or no longer on the timeline. Keep captions out of the list.
    static func cover(for project: Project) -> Cover? {
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        let pictures = project.clips.lazy.filter { assets[$0.assetID]?.kind != .audio }
        guard let first = pictures.min(by: { a, b in
            a.timelineStartTicks == b.timelineStartTicks
                ? a.track > b.track : a.timelineStartTicks < b.timelineStartTicks
        }), var asset = assets[first.assetID] else { return nil }
        asset.captionCues = nil
        let tick = first.reversed ? first.sourceStartTicks + first.sourceDurationTicks - 1 : first.sourceStartTicks
        return Cover(asset: asset, tick: tick)
    }
}

enum WorkspaceProjects {
    static let legacyID = "legacy"

    static func folder() throws -> URL {
        let fm = FileManager.default
        let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true)
            .appendingPathComponent("ZXCWorkspace", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func url(for id: String, root: URL? = nil) throws -> URL {
        guard id == legacyID || UUID(uuidString: id) != nil else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let name = id == legacyID ? "project.json" : "draft-" + id + ".json"
        return try (root ?? folder()).appendingPathComponent(name)
    }

    static func readDocument(_ id: String, root: URL? = nil) throws -> ProjectDocument {
        try JSONDecoder().decode(ProjectDocument.self, from: Data(contentsOf: existingDocument(id, root: root)))
    }

    static func read(_ id: String, root: URL? = nil) throws -> Project {
        try readDocument(id, root: root).activeProject
    }

    static func save(_ project: Project, id: String, root: URL? = nil) throws {
        let path = try url(for: id, root: root)
        // The flat snapshot writer is legacy-only. Never overwrite an
        // envelope (or a damaged/unreadable file) with its active timeline.
        if FileManager.default.fileExists(atPath: path.path) ||
            (try? FileManager.default.destinationOfSymbolicLink(atPath: path.path)) != nil {
            _ = try JSONDecoder().decode(Project.self, from: Data(contentsOf: existingDocument(id, root: root)))
        }
        try JSONEncoder().encode(project).write(to: path, options: .atomic)
    }

    /// The caller owns an exact prior document, not only a selected sequence.
    /// The first explicit edit migrates legacy bytes atomically; opening or
    /// listing a legacy document never rewrites it.
    static func saveDocument(_ document: ProjectDocument, id: String, expected: ProjectDocument?,
                             root: URL? = nil) throws {
        let path = try url(for: id, root: root)
        if let expected {
            guard try readDocument(id, root: root) == expected else { throw SequenceDocumentError.staleSequence }
            try JSONEncoder().encode(document).write(to: path, options: .atomic)
        } else {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: path.path)) == nil else {
                throw CocoaError(.fileWriteUnknown)
            }
            let pending = path.appendingPathExtension("pending-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pending) }
            try JSONEncoder().encode(document).write(to: pending, options: .withoutOverwriting)
            try FileManager.default.moveItem(at: pending, to: path)
        }
    }

    /// Keep a legacy-format, single default sequence readable by older
    /// releases until the user actually creates/renames a sequence. Once a
    /// document has been promoted, never silently downgrade its envelope.
    static func saveEditingDocument(_ document: ProjectDocument, id: String,
                                    expected: ProjectDocument?, root: URL? = nil) throws {
        let path = try url(for: id, root: root)
        let defaultOnly = document.sequences.count == 1 &&
            document.activeSequenceID == ProjectDocument.legacySequenceID &&
            document.sequences.first?.title == "Sequence 1"
        var legacy = expected == nil
        if let expected {
            guard try readDocument(id, root: root) == expected else { throw SequenceDocumentError.staleSequence }
            legacy = (try? JSONDecoder().decode(Project.self, from: Data(contentsOf: path))) != nil
        }
        guard defaultOnly, legacy else {
            try saveDocument(document, id: id, expected: expected, root: root)
            return
        }
        if expected != nil {
            try save(document.activeProject, id: id, root: root)
        } else {
            let pending = path.appendingPathExtension("pending-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pending) }
            try JSONEncoder().encode(document.activeProject).write(to: pending, options: .withoutOverwriting)
            try FileManager.default.moveItem(at: pending, to: path)
        }
    }

    // User-entered text is only ever file content. The sibling filename
    // comes from the same validated UUID or legacy ID as the project.
    private static func titleURL(_ document: URL) -> URL {
        document.deletingPathExtension().appendingPathExtension("title")
    }

    static func validTitle(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80, name.utf8.count <= 512,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return name
    }

    private static func title(for document: URL) -> String? {
        let path = titleURL(document)
        guard let info = try? path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize, size <= 512,
              let text = try? String(contentsOf: path, encoding: .utf8) else { return nil }
        return validTitle(text)
    }

    private static func existingDocument(_ id: String, root: URL?) throws -> URL {
        let path = try url(for: id, root: root)
        let info = try path.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false else { throw CocoaError(.fileReadUnknown) }
        return path
    }

    static func rename(_ id: String, title: String, root: URL? = nil) throws {
        guard let value = validTitle(title) else { throw CocoaError(.fileWriteInvalidFileName) }
        let source = try existingDocument(id, root: root)
        try Data(value.utf8).write(to: titleURL(source), options: .atomic)
    }

    /// Delete only the selected document and its title. Imported media may be
    /// shared by copies, other drafts, or an unfinished export; never delete it.
    static func remove(_ id: String, root: URL? = nil) throws {
        let document = try existingDocument(id, root: root)
        let fm = FileManager.default
        let name = titleURL(document)
        // Stage the optional title so a failed deletion leaves the draft intact.
        // Moving within the workspace never follows a title symlink.
        let staged = name.appendingPathExtension("deleting-" + UUID().uuidString)
        // fileExists follows links, including dangling ones. Refuse them
        // explicitly before assessing an optional title.
        guard (try? fm.destinationOfSymbolicLink(atPath: name.path)) == nil else {
            throw CocoaError(.fileWriteUnknown)
        }
        let hasTitle = fm.fileExists(atPath: name.path)
        if hasTitle {
            let info = try name.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink == false else {
                throw CocoaError(.fileWriteUnknown)
            }
            try fm.moveItem(at: name, to: staged)
        }
        do {
            let result = document.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.unlink(path)
            }
            guard result == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            if hasTitle { try fm.moveItem(at: staged, to: name) }
            throw error
        }
        // A failed cleanup cannot resurrect the deleted project or touch media.
        if hasTitle {
            _ = staged.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.unlink(path)
            }
        }
    }

    /// Save a byte-for-byte copy after validation. The documents can diverge
    /// independently while referencing the same immutable originals.
    @discardableResult
    static func duplicate(_ id: String, title: String, root: URL? = nil) throws -> String {
        guard let value = validTitle(title) else { throw CocoaError(.fileWriteInvalidFileName) }
        let source = try existingDocument(id, root: root)
        let bytes = try Data(contentsOf: source)
        _ = try JSONDecoder().decode(ProjectDocument.self, from: bytes)
        let newID = UUID().uuidString
        let destination = try url(for: newID, root: root)
        let name = titleURL(destination)
        let pending = destination.appendingPathExtension("pending")
        let fm = FileManager.default
        // Publish the project last so the library cannot see a partial copy.
        try bytes.write(to: pending, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: pending) }
        try Data(value.utf8).write(to: name, options: .withoutOverwriting)
        do { try fm.moveItem(at: pending, to: destination) }
        catch {
            try? fm.removeItem(at: name)
            throw error
        }
        return newID
    }

    /// Publish an imported draft last, never replacing an existing document.
    static func publishImported(_ project: Project, title: String, root: URL? = nil) throws -> String {
        try publishImportedBytes(JSONEncoder().encode(project), title: title, root: root)
    }

    static func publishImported(_ document: ProjectDocument, title: String, root: URL? = nil) throws -> String {
        try publishImportedBytes(JSONEncoder().encode(document), title: title, root: root)
    }

    private static func publishImportedBytes(_ bytes: Data, title: String, root: URL?) throws -> String {
        guard let value = validTitle(title) else { throw CocoaError(.fileWriteInvalidFileName) }
        let id = UUID().uuidString
        let destination = try url(for: id, root: root)
        let name = titleURL(destination)
        let pending = destination.appendingPathExtension("pending")
        let fm = FileManager.default
        try bytes.write(to: pending, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: pending) }
        try Data(value.utf8).write(to: name, options: .withoutOverwriting)
        do { try fm.moveItem(at: pending, to: destination) }
        catch { try? fm.removeItem(at: name); throw error }
        return id
    }

    /// Read only the chosen regular draft and its own display title. The
    /// proposal and the subsequent write both use this exact snapshot.
    static func backupSnapshot(_ id: String, root: URL? = nil) throws -> (document: ProjectDocument, title: String) {
        let document = try existingDocument(id, root: root)
        let value = try JSONDecoder().decode(ProjectDocument.self, from: Data(contentsOf: document))
        let fallback = value.assets.first.map {
            URL(fileURLWithPath: $0.filename).deletingPathExtension().lastPathComponent
        } ?? String(localized: "Untitled project")
        return (value, title(for: document) ?? fallback)
    }

    static func list(root: URL? = nil) throws -> [WorkspaceDraft] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(at: root ?? folder(), includingPropertiesForKeys: Array(keys))
        return urls.compactMap { url -> WorkspaceDraft? in
            let name = url.lastPathComponent
            let id: String
            if name == "project.json" { id = legacyID }
            else if name.hasPrefix("draft-"), url.pathExtension == "json",
                    UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.dropFirst(6))) != nil {
                id = String(url.deletingPathExtension().lastPathComponent.dropFirst(6))
            } else { return nil }
            guard let resources = try? url.resourceValues(forKeys: keys),
                  resources.isRegularFile == true, resources.isSymbolicLink != true else { return nil }
            let document = try? readDocument(id, root: root)
            let project = document?.activeProject
            let fallback = project?.assets.first.map {
                URL(fileURLWithPath: $0.filename).deletingPathExtension().lastPathComponent
            } ?? (project == nil ? String(localized: "Unreadable draft") : String(localized: "Untitled project"))
            let ticks = project?.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
            return WorkspaceDraft(id: id, title: title(for: url) ?? fallback,
                                  clipCount: document?.sequences.reduce(0) { $0 + $1.clips.count },
                                  modified: resources.contentModificationDate ?? .distantPast,
                                  durationTicks: ticks, cover: project.flatMap { WorkspaceDraft.cover(for: $0) },
                                  documentBytes: project == nil ? nil : resources.fileSize.map { Int64($0) },
                                  mediaReferences: project?.assets.map { value in
                                      var source = value; source.captionCues = nil; return source
                                  } ?? [])
        }.sorted { $0.modified == $1.modified ? $0.id < $1.id : $0.modified > $1.modified }
    }
}

#if DEBUG
extension WorkspaceProjects {
    /// Only called with the disposable simulator fixture containing a legacy photo.
    @MainActor
    static func qualifyLibrary(in root: URL) throws -> String {
        let original = try url(for: legacyID, root: root)
        let before = try Data(contentsOf: original)
        let first = try read(legacyID, root: root)
        let existing = try list(root: root)
        let count = existing.count
        let savedDocuments = try Dictionary(uniqueKeysWithValues: existing.map { draft in
            (draft.id, try Data(contentsOf: url(for: draft.id, root: root)))
        })
        try rename(legacyID, title: "  Studio / original  ", root: root)
        let copy = try duplicate(legacyID, title: "Second edit", root: root)
        let rows = try list(root: root)
        guard UUID(uuidString: copy) != nil, rows.count == count + 1,
              rows.first(where: { $0.id == legacyID })?.title == "Studio / original",
              let row = rows.first(where: { $0.id == copy }), row.title == "Second edit",
              row.cover?.asset.id == first.assets.first?.id, row.cover?.tick == 0,
              try read(copy, root: root) == first, validTitle(" \n ") == nil,
              (try? url(for: "../legacy", root: root)) == nil else { throw CocoaError(.fileReadCorruptFile) }
        let measured = ProjectFootprint.measure(ProjectFootprint.inputs(rows))
        // Repeated clips and copied drafts refer to one shared source set.
        let uniqueSources = try Set(first.assets.map { try MediaPipeline.mediaURL(for: $0).standardizedFileURL })
        let sourceBytes = try uniqueSources.reduce(Int64(0)) {
            $0 + Int64(try Data(contentsOf: $1).count)
        }
        let copiedDocument = try Data(contentsOf: url(for: copy, root: root))
        guard measured[legacyID] == Int64(before.count) + sourceBytes,
              measured[copy] == Int64(copiedDocument.count) + sourceBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try rename(copy, title: "Version B", root: root)
        try save(Project(), id: copy, root: root)
        let changedRows = try list(root: root)
        let changedSizes = ProjectFootprint.measure(ProjectFootprint.inputs(changedRows))
        let emptyDocument = try Data(contentsOf: url(for: copy, root: root))
        guard changedSizes[copy] == Int64(emptyDocument.count),
              let large = changedSizes[legacyID], large > Int64(emptyDocument.count) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let unavailable = ProjectFootprint.measure([
            .init(id: "missing", documentBytes: 1, sources: [root.appendingPathComponent("missing-asset")])
        ])
        guard unavailable["missing"] == nil else { throw CocoaError(.fileReadCorruptFile) }
        guard try Data(contentsOf: original) == before,
              try list(root: root).first(where: { $0.id == copy })?.title == "Version B",
              try read(copy, root: root).clips.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        // A second copy still references the original source. Remove it and
        // the independently edited copy, but leave the legacy and media intact.
        let shared = try duplicate(legacyID, title: "Shared deletion witness", root: root)
        guard let source = first.assets.first else { throw CocoaError(.fileReadCorruptFile) }
        let media = try MediaPipeline.mediaURL(for: source)
        let sourceBefore = try Data(contentsOf: media)
        try remove(shared, root: root)
        try remove(copy, root: root)
        guard try list(root: root).count == count,
              try Data(contentsOf: original) == before,
              (try? read(shared, root: root)) == nil,
              (try? read(copy, root: root)) == nil,
              (try? remove("../legacy", root: root)) == nil,
              !FileManager.default.fileExists(atPath: titleURL(try url(for: shared, root: root)).path),
              !FileManager.default.fileExists(atPath: titleURL(try url(for: copy, root: root)).path),
              try Set(list(root: root).map(\.id)) == Set(savedDocuments.keys),
              try savedDocuments.allSatisfy({ entry in try Data(contentsOf: url(for: entry.key, root: root)) == entry.value }),
              try Data(contentsOf: media) == sourceBefore else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // An unreadable draft can still be removed, but a directory or link
        // masquerading as a project must never be followed or deleted.
        let brokenID = UUID().uuidString
        let broken = try url(for: brokenID, root: root)
        try Data("invalid JSON".utf8).write(to: broken)
        try remove(brokenID, root: root)
        guard !FileManager.default.fileExists(atPath: broken.path) else { throw CocoaError(.fileReadCorruptFile) }
        let directoryID = UUID().uuidString
        let directory = try url(for: directoryID, root: root)
        let witness = directory.appendingPathComponent("keep")
        let witnessBytes = Data("must survive".utf8)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try witnessBytes.write(to: witness)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard (try? remove(directoryID, root: root)) == nil,
              try Data(contentsOf: witness) == witnessBytes else { throw CocoaError(.fileReadCorruptFile) }
        let linkID = UUID().uuidString
        let link = try url(for: linkID, root: root)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        defer { try? FileManager.default.removeItem(at: link) }
        guard (try? remove(linkID, root: root)) == nil,
              try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
              try Data(contentsOf: original) == before else { throw CocoaError(.fileReadCorruptFile) }
        let titleLinkID = try duplicate(legacyID, title: "Title link witness", root: root)
        let titleLinkDocument = try url(for: titleLinkID, root: root)
        let sidecar = titleURL(titleLinkDocument)
        try FileManager.default.removeItem(at: sidecar)
        let absent = root.appendingPathComponent("missing-title-" + UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: absent)
        defer {
            try? FileManager.default.removeItem(at: sidecar)
            try? FileManager.default.removeItem(at: titleLinkDocument)
        }
        guard (try? remove(titleLinkID, root: root)) == nil,
              try FileManager.default.destinationOfSymbolicLink(atPath: sidecar.path) == absent.path,
              try Data(contentsOf: titleLinkDocument) == before,
              !(try FileManager.default.contentsOfDirectory(atPath: root.path)).contains(where: { $0.contains(".deleting-") })
        else { throw CocoaError(.fileReadCorruptFile) }
        return "Project library: rename, independent copy, deletion preserves original document and shared source bytes; refuses links. | PROJECT_SIZE_V1: exact document plus unique referenced originals, empty edit smaller, missing source unknown."
    }
}
#endif
