// SPDX-License-Identifier: MIT
import EditingCore
import Foundation

/// The queue persists stable status values, existing diagnostic text and
/// original user names. Translate only at the UI boundary.
enum ExportStudioText {
    static func string(_ english: String) -> String {
        // The queue may also return a diagnostic from a shared editor service
        // (or a localized system error). Don't replace those with an empty key.
        let bundle = Bundle.main
        let text = bundle.localizedString(forKey: english, value: english, table: "ExportStudio")
        return text == english
            ? bundle.localizedString(forKey: english, value: english, table: nil)
            : text
    }

    /// The format always comes from a controlled catalog key. File names,
    /// preset names and project titles are data, never format strings.
    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: string(key), locale: .current, arguments: arguments)
    }

    static func preset(_ preset: ExportPreset) -> String {
        ExportPreset.standard.contains(preset) ? string(preset.name) : preset.name
    }

    static func status(_ status: ExportJob.Status) -> String {
        switch status {
        case .waiting: string("Waiting")
        case .retrying: string("Retrying")
        case .preparing: string("Preparing")
        case .rendering: string("Rendering")
        case .checking: string("Checking")
        case .failed: string("Failed")
        case .interrupted: string("Interrupted")
        case .cancelled: string("Cancelled")
        case .completed: string("Completed")
        }
    }
}
