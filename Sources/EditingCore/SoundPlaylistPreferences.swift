// SPDX-License-Identifier: MIT
import Foundation

/// Small device-local metadata only. Uses the same library identities as the
/// existing player, with a separate bounded preferences record; old versions
/// can still read their original sound folders without encountering new files.
public enum SoundPlaylistPreferences {
    public static let key = "angel.sound.playlists.v1"

    public static func decode(_ data: Data) throws -> SoundPlaylists {
        try data.isEmpty ? SoundPlaylists() : SoundPlaylists(encoded: data)
    }

    /// Synchronous main-actor compare-before-write prevents two editor windows
    /// from silently replacing each other's ordered playlist edits.
    @MainActor public static func update(_ expected: Data, defaults: UserDefaults = .standard,
                                  availableSoundIDs: Set<UUID>? = nil,
                                  change: (inout SoundPlaylists) throws -> Void) throws -> Data {
        let actual: Data
        if let stored = defaults.object(forKey: key) {
            guard let stored = stored as? Data, !stored.isEmpty else { throw SoundShelf.Issue.corrupt }
            actual = stored
        } else { actual = Data() }
        guard actual == expected else { throw SoundShelf.Issue.stale }
        let before = try decode(actual)
        var book = before
        try change(&book)
        // Historical references remain visible, but every newly added
        // membership must still exist in the leased catalogue.
        if let availableSoundIDs {
            for list in book.playlists {
                let previous=Set(before[list.id]?.members ?? [])
                guard list.members.allSatisfy({ previous.contains($0) || availableSoundIDs.contains($0) })
                else { throw SoundShelf.Issue.unavailable }
            }
        }
        let saved = try book.encoded()
        defaults.set(saved, forKey: key)
        return saved
    }
}
