// SPDX-License-Identifier: MIT
import Foundation

/// Match display titles, individual tags and file types without opening media.
/// Rebuild after a library change. Search and sorting reuse the folded text.
public struct SoundShelfSearch: Sendable {
    public enum Sort: String, Sendable, CaseIterable {
        case recent, title, shortest, longest, largest
    }
    private struct Entry: Sendable {
        let item: SoundShelf.Item
        let key: String
        let terms: String
        let labels: [String]
    }
    private let entries: [Entry]
    private let tagNames: [String: String]
    public let tags: [String]
    public let bytes: Int64
    public var count: Int { entries.count }

    public init(_ items: [SoundShelf.Item]) {
        var unique: [String: String] = [:]
        var total: Int64 = 0
        entries = items.map { item in
            let key = Self.fold(item.title)
            let ext = item.filename.split(separator: ".").last.map(String.init) ?? ""
            let labels = item.tags.map { tag in
                let field = Self.fold(tag)
                if unique[field] == nil { unique[field] = tag }
                return field
            }
            total += min(Int64.max - total, item.bytes)
            return Entry(item: item, key: key, terms: ([key, ext] + labels).joined(separator: "\n"), labels: labels)
        }
        tagNames = unique
        tags = unique.sorted { $0.key < $1.key }.map(\.value)
        bytes = total
    }

    /// Keep a filter selected even when the file providing its display
    /// spelling was renamed or removed and an equivalent tag remains.
    public func displayTag(matching value: String) -> String? {
        tagNames[Self.fold(value)]
    }

    public func results(query: String, favorites: Bool, tag: String? = nil, sort: Sort) -> [SoundShelf.Item] {
        let words = Self.fold(String(query.prefix(240))).split(whereSeparator: \.isWhitespace).map(String.init)
        let chosen = tag.map(Self.fold)
        let matches = entries.filter { entry in
            if favorites && !entry.item.favorite { return false }
            if let chosen, !entry.labels.contains(chosen) { return false }
            return words.allSatisfy { entry.terms.contains($0) }
        }
        return matches.sorted { lhs, rhs in
            switch sort {
            case .recent: break
            case .title:
                if lhs.key != rhs.key { return lhs.key < rhs.key }
            case .shortest:
                if lhs.item.duration != rhs.item.duration { return lhs.item.duration < rhs.item.duration }
            case .longest:
                if lhs.item.duration != rhs.item.duration { return lhs.item.duration > rhs.item.duration }
            case .largest:
                if lhs.item.bytes != rhs.item.bytes { return lhs.item.bytes > rhs.item.bytes }
            }
            if lhs.item.added != rhs.item.added { return lhs.item.added > rhs.item.added }
            return lhs.item.id.uuidString < rhs.item.id.uuidString
        }.map(\.item)
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }
}
