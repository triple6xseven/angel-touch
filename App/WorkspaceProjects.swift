import Foundation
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

    static func read(_ id: String, root: URL? = nil) throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(contentsOf: url(for: id, root: root)))
    }

    static func save(_ project: Project, id: String, root: URL? = nil) throws {
        try JSONEncoder().encode(project).write(to: url(for: id, root: root), options: .atomic)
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

    /// Save a byte-for-byte copy after validation. The documents can diverge
    /// independently while referencing the same immutable originals.
    @discardableResult
    static func duplicate(_ id: String, title: String, root: URL? = nil) throws -> String {
        guard let value = validTitle(title) else { throw CocoaError(.fileWriteInvalidFileName) }
        let source = try existingDocument(id, root: root)
        let bytes = try Data(contentsOf: source)
        _ = try JSONDecoder().decode(Project.self, from: bytes)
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
        guard let value = validTitle(title) else { throw CocoaError(.fileWriteInvalidFileName) }
        let bytes = try JSONEncoder().encode(project)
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

    static func list(root: URL? = nil) throws -> [WorkspaceDraft] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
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
            let project = try? read(id, root: root)
            let fallback = project?.assets.first.map {
                URL(fileURLWithPath: $0.filename).deletingPathExtension().lastPathComponent
            } ?? (project == nil ? String(localized: "Unreadable draft") : String(localized: "Untitled project"))
            let ticks = project?.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
            return WorkspaceDraft(id: id, title: title(for: url) ?? fallback, clipCount: project?.clips.count,
                                  modified: resources.contentModificationDate ?? .distantPast,
                                  durationTicks: ticks, cover: project.flatMap { WorkspaceDraft.cover(for: $0) })
        }.sorted { $0.modified == $1.modified ? $0.id < $1.id : $0.modified > $1.modified }
    }
}

#if DEBUG
extension WorkspaceProjects {
    /// Only called with the disposable simulator fixture containing a legacy photo.
    static func qualifyLibrary(in root: URL) throws -> String {
        let original = try url(for: legacyID, root: root)
        let before = try Data(contentsOf: original)
        let first = try read(legacyID, root: root)
        let count = try list(root: root).count
        try rename(legacyID, title: "  Studio / original  ", root: root)
        let copy = try duplicate(legacyID, title: "Second edit", root: root)
        let rows = try list(root: root)
        guard UUID(uuidString: copy) != nil, rows.count == count + 1,
              rows.first(where: { $0.id == legacyID })?.title == "Studio / original",
              let row = rows.first(where: { $0.id == copy }), row.title == "Second edit",
              row.cover?.asset.id == first.assets.first?.id, row.cover?.tick == 0,
              try read(copy, root: root) == first, validTitle(" \n ") == nil,
              (try? url(for: "../legacy", root: root)) == nil else { throw CocoaError(.fileReadCorruptFile) }
        try rename(copy, title: "Version B", root: root)
        try save(Project(), id: copy, root: root)
        guard try Data(contentsOf: original) == before,
              try list(root: root).first(where: { $0.id == copy })?.title == "Version B",
              try read(copy, root: root).clips.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return "Project library: renamed legacy draft, copied its source references and edited the copy independently."
    }
}
#endif
