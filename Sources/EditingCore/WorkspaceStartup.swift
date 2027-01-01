import Foundation

/// A cold launch is private by default. Only an explicit preference can
/// authorize returning to a saved project identity. No file names or media
/// are published through this preference.
public enum WorkspaceStartup {
    public static let resumeKey = "angel.startup.resumeLastProject.v1"
    public static let lastProjectKey = "angel.startup.lastProjectID.v1"

    public static func validID(_ value: String) -> Bool {
        value == "legacy" || UUID(uuidString: value) != nil
    }

    public static func resumeID(defaults: UserDefaults = .standard, interruptedID: String? = nil) -> String? {
        guard defaults.bool(forKey: resumeKey),
              let id = defaults.string(forKey: lastProjectKey), validID(id),
              id != interruptedID else { return nil }
        return id
    }

    public static func remember(_ id: String, defaults: UserDefaults = .standard) {
        guard validID(id) else { return }
        defaults.set(id, forKey: lastProjectKey)
    }

    public static func forget(_ id: String, defaults: UserDefaults = .standard) {
        if defaults.string(forKey: lastProjectKey) == id {
            defaults.removeObject(forKey: lastProjectKey)
        }
    }
}


/// An atomic, local-only receipt written before a saved draft reaches native
/// preview initialization. It contains no title, media path, or project bytes.
/// A previous process may have crashed or been interrupted; do not infer why.
public struct ProjectOpenAttempt: Codable, Equatable, Sendable {
    public let projectID: String
    public let token: UUID

    public static func read(at url: URL) -> Self? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, (1...256).contains(size),
              let data = try? Data(contentsOf: url),
              let attempt = try? JSONDecoder().decode(Self.self, from: data),
              WorkspaceStartup.validID(attempt.projectID) else { return nil }
        return attempt
    }

    public static func begin(_ id: String, at url: URL) throws -> Self {
        guard WorkspaceStartup.validID(id),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil
        else { throw CocoaError(.fileWriteInvalidFileName) }
        let attempt = Self(projectID: id, token: UUID())
        try JSONEncoder().encode(attempt).write(to: url, options: .atomic)
        return attempt
    }

    /// An older completion cannot clear a later explicit retry.
    public func finish(at url: URL) throws {
        guard Self.read(at: url) == self else { return }
        try FileManager.default.removeItem(at: url)
    }
}
