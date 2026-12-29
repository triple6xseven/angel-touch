import Foundation

/// Preference only. The Photos transaction still requires a separate explicit
/// confirmation, current asset identity and verified rendered content.
public enum MarkupOutputMode: String, CaseIterable, Sendable {
    case copies, editOriginal
    public static let storageKey = "angel.fastMarkup.outputMode.v1"
    public static func read(_ value: String?) -> Self { value.flatMap(Self.init(rawValue:)) ?? .copies }
}
