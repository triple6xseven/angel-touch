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
    // The canonical recent order is the secondary ordering of every sort.
    // Other orders retain only integer positions in the immutable catalogue.
    private let entries: [Entry]
    private let orderedPositions: [Sort: [Int]]
    private let tagNames: [String: String]
    public let tags: [String]
    public let bytes: Int64
    public var count: Int { entries.count }

    public init(_ items: [SoundShelf.Item]) {
        var unique: [String: String] = [:]
        var total: Int64 = 0
        let prepared = items.map { item in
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
        let recent = prepared.sorted {
            if $0.item.added != $1.item.added { return $0.item.added > $1.item.added }
            return $0.item.id.uuidString < $1.item.id.uuidString
        }
        entries = recent
        var orders: [Sort: [Int]] = [:]
        for sort in Sort.allCases where sort != .recent {
            orders[sort] = recent.indices.sorted { lhs, rhs in
                let a = recent[lhs], b = recent[rhs]
                switch sort {
                case .recent: break
                case .title:
                    if a.key != b.key { return a.key < b.key }
                case .shortest:
                    if a.item.duration != b.item.duration { return a.item.duration < b.item.duration }
                case .longest:
                    if a.item.duration != b.item.duration { return a.item.duration > b.item.duration }
                case .largest:
                    if a.item.bytes != b.item.bytes { return a.item.bytes > b.item.bytes }
                }
                // Earlier position is precisely the original date/UUID tie
                // break, including stable order for identical standalone rows.
                return lhs < rhs
            }
        }
        orderedPositions = orders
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
        func accepts(_ entry: Entry) -> Bool {
            if favorites && !entry.item.favorite { return false }
            if let chosen, !entry.labels.contains(chosen) { return false }
            return words.allSatisfy { entry.terms.contains($0) }
        }
        if sort == .recent {
            return entries.compactMap { accepts($0) ? $0.item : nil }
        }
        return (orderedPositions[sort] ?? []).compactMap { position in
            let entry = entries[position]
            return accepts(entry) ? entry.item : nil
        }
    }

    private static func fold(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }
}
