// SPDX-License-Identifier: MIT
import Foundation

extension SoundShelf {
    /// Suggest a library label without modifying the file's title or using it
    /// as a path. Keep a second copy recognizable when only other tags change.
    public static func suggestedName(for fields: MediaTagFields, source: String, suffix: String) throws -> String {
        let marker = try title(suffix)
        let base = try? title(source)
        if let embedded = try? title(fields.title) {
            let options: String.CompareOptions = [.caseInsensitive, .widthInsensitive]
            let locale = Locale(identifier: "en_US_POSIX")
            if base?.folding(options: options, locale: locale) != embedded.folding(options: options, locale: locale) {
                return embedded
            }
        }
        let ending = " · " + marker
        guard let base, ending.count < maximumTitleLength else { return marker }
        var prefix = String(base.prefix(maximumTitleLength - ending.count))
        while !prefix.isEmpty {
            let name = prefix.trimmingCharacters(in: .whitespacesAndNewlines) + ending
            if let value = try? title(name) { return value }
            prefix.removeLast()
        }
        return marker
    }
}
