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

    public static func resumeID(defaults: UserDefaults = .standard) -> String? {
        guard defaults.bool(forKey: resumeKey),
              let id = defaults.string(forKey: lastProjectKey), validID(id) else { return nil }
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
