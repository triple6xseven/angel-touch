// SPDX-License-Identifier: MIT

/// Only the library sort preference persists. No project identity, name,
/// search query, or media path is stored in this preference.
public enum ProjectListOrder: String, CaseIterable, Sendable {
    case recent = "recent"
    case name = "name"
    case clips = "clips"
    case largest = "largest"
    case smallest = "smallest"

    public static let storageKey = "angel.projects.order.v1"

    public static func resolve(_ stored: String?) -> Self {
        stored.flatMap(Self.init(rawValue:)) ?? .recent
    }
}
