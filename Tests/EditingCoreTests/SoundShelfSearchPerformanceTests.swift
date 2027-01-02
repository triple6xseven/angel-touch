// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SoundShelfSearchPerformanceTests: XCTestCase {
    private func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                      locale: Locale(identifier: "en_US_POSIX"))
    }

    private func reference(_ rows: [SoundShelf.Item], query: String, favorite: Bool,
                           tag: String?, sort: SoundShelfSearch.Sort) -> [SoundShelf.Item] {
        let words = folded(String(query.prefix(240))).split(whereSeparator: \.isWhitespace).map(String.init)
        let chosen = tag.map(folded)
        return rows.filter { item in
            let labels = item.tags.map(folded)
            let suffix = item.filename.split(separator: ".").last.map(String.init) ?? ""
            let terms = ([folded(item.title), suffix] + labels).joined(separator: "\n")
            return (!favorite || item.favorite) && (chosen == nil || labels.contains(chosen!))
                && words.allSatisfy { terms.contains($0) }
        }.sorted { lhs, rhs in
            switch sort {
            case .recent: break
            case .title:
                if folded(lhs.title) != folded(rhs.title) { return folded(lhs.title) < folded(rhs.title) }
            case .shortest:
                if lhs.duration != rhs.duration { return lhs.duration < rhs.duration }
            case .longest:
                if lhs.duration != rhs.duration { return lhs.duration > rhs.duration }
            case .largest:
                if lhs.bytes != rhs.bytes { return lhs.bytes > rhs.bytes }
            }
            if lhs.added != rhs.added { return lhs.added > rhs.added }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    func testEverySortKeepsExactFilteredOrderingAndTagSpelling() throws {
        var rows: [SoundShelf.Item] = []
        for i in 0..<72 {
            let uid = UUID(uuidString: String(format: "00000000-0000-4000-8000-%012llX", Int64(i)))!
            let title = ["Café", "CAFE", "Ｂｅａｔ", "Осень", "Rush", "Beat"][i % 6]
            let tags = [["FOLEY", "night"], ["café", "Rain"], ["Foley"], ["Осень"]][i % 4]
            let item = try SoundShelf.Item(id: uid, title: title, duration: Double(i % 5 + 1),
                bytes: Int64(i % 7 + 1), fileExtension: i % 2 == 0 ? "wav" : "m4a",
                digest: Data(repeating: UInt8(i), count: 32), added: Date(timeIntervalSince1970: Double(i%3)))
            rows.append(try item.editing(title: title, tags: tags, favorite: i % 3 == 0))
        }
        // Standalone snapshots may even include the same ID/date twice;
        // tied rows must retain caller order, including differing tags.
        rows.insert(try rows[0].editing(title: rows[0].title, tags: ["Foley", "night"], favorite: true), at: 1)
        for input in [rows, Array(rows.reversed())] {
            let search = SoundShelfSearch(input)
            let firstFoley = input.flatMap(\.tags).first { folded($0) == "foley" }
            XCTAssertEqual(search.displayTag(matching: "Foley"), firstFoley)
            for sort in SoundShelfSearch.Sort.allCases {
                for query in ["", "cafe", "beat", "wav", "осень", "rain m4a", "missing"] {
                    for tag in [nil, "foley", "café", "night", "unknown"] as [String?] {
                        for fav in [false, true] {
                            XCTAssertEqual(search.results(query: query, favorites: fav, tag: tag, sort: sort),
                                           reference(input, query: query, favorite: fav, tag: tag, sort: sort))
                        }
                    }
                }
            }
        }
    }
}
