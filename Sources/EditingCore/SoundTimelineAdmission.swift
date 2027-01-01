// SPDX-License-Identifier: MIT
import Foundation

/// A deliberate, bounded snapshot of displayed sounds in timeline order.
/// Captures full item revisions, not just identifiers, and never truncates.
public struct SoundTimelineAdmission: Equatable, Sendable {
    public static let maximumCount = ImportBatch.maximumCount
    public static let maximumBytes: Int64 = 512 * 1_024 * 1_024
    public let items: [SoundShelf.Item]
    public let bytes: Int64

    public init(_ items: [SoundShelf.Item]) throws {
        guard !items.isEmpty, items.count <= Self.maximumCount else { throw SoundShelf.Issue.full }
        var seen = Set<UUID>()
        var total: Int64 = 0
        for item in items {
            guard seen.insert(item.id).inserted else { throw SoundShelf.Issue.duplicate }
            guard item.bytes <= Self.maximumBytes-total else { throw SoundShelf.Issue.tooLarge }
            total += item.bytes
        }
        self.items = items
        bytes = total
    }

    /// Check all captured revisions before admitting any project import.
    public func validate(available: [SoundShelf.Item]) throws {
        let current = Dictionary(available.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        guard items.allSatisfy({ current[$0.id] == $0 }) else { throw SoundShelf.Issue.stale }
    }
}
