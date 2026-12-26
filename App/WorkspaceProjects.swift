import Foundation
import EditingCore

/// A draft is a project document, not a second media copy. Existing installations
/// keep their original project.json; newly created drafts have stable UUID names.
struct WorkspaceDraft: Identifiable {
    let id: String
    let title: String
    let clipCount: Int?
    let modified: Date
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
            let title: String
            if let project, let asset = project.assets.first {
                title = URL(fileURLWithPath: asset.filename).deletingPathExtension().lastPathComponent
            } else { title = project == nil ? "Unreadable draft" : "Untitled project" }
            return WorkspaceDraft(id: id, title: title, clipCount: project?.clips.count,
                                  modified: resources.contentModificationDate ?? .distantPast)
        }.sorted { $0.modified == $1.modified ? $0.id < $1.id : $0.modified > $1.modified }
    }
}
