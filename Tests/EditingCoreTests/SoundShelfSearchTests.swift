// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SoundShelfSearchTests: XCTestCase {
    private func item(_ name: String, _ seconds: Int, _ tags: [String], favorite: Bool = false,
                      suffix: String = "wav") throws -> SoundShelf.Item {
        try SoundShelf.Item(id: UUID(), title: name, duration: Double(seconds), bytes: Int64(1_000 - seconds),
                            fileExtension: suffix, digest: Data(repeating: UInt8(seconds), count: 32),
                            added: Date(timeIntervalSince1970: Double(seconds)))
            .editing(title: name, tags: tags, favorite: favorite)
    }

    func testTitleTagAndTypeComposeWithoutExposingInternalIdentifiers() throws {
        let rain = try item("Café дождь", 5, ["Осень", "fOLeY"], favorite: true, suffix: "m4a")
        let splash = try item("Splash", 3, ["FOLEY"])
        let search = SoundShelfSearch([rain, splash])
        XCTAssertEqual(search.count, 2)
        XCTAssertEqual(search.tags.count, 2)
        XCTAssertEqual(search.bytes, 1_992)
        XCTAssertEqual(search.results(query: "осень cAfe ДОЖ m4a", favorites: true, sort: .title), [rain])
        XCTAssertEqual(search.results(query: "wav", favorites: true, sort: .recent), [])
        XCTAssertEqual(search.results(query: "", favorites: false, tag: "Foley", sort: .shortest), [splash, rain])
        XCTAssertEqual(search.results(query: "fO", favorites: false, tag: "Fol", sort: .longest), [])
        XCTAssertEqual(search.results(query: rain.id.uuidString, favorites: false, sort: .recent), [])
    }

    func testOrderingIsStableAcrossReloadAndFilteredUpdates() throws {
        let a = try item("Zulu", 7, [])
        let b = try item("Alba", 2, ["Fresh"])
        let c = try item("Beat", 7, [])
        let search = SoundShelfSearch([a, b, c])
        XCTAssertEqual(search.results(query: "", favorites: false, sort: .title), [b, c, a])
        XCTAssertEqual(search.results(query: "", favorites: false, sort: .largest).first, b)
        XCTAssertEqual(search.results(query: "", favorites: false, sort: .longest).last, b)
        for sort in SoundShelfSearch.Sort.allCases {
            XCTAssertEqual(search.results(query: "", favorites: false, sort: sort),
                           SoundShelfSearch([b, c, a]).results(query: "", favorites: false, sort: sort))
        }
        XCTAssertEqual(SoundShelfSearch([]).results(query: "", favorites: false, sort: .recent), [])
    }

    func testSelectedTagUsesCurrentSpellingAfterRemovalAndEdit() throws {
        let rain = try item("Rain", 1, ["CAFÉ", "FX"])
        let street = try item("Street", 2, ["Cafe", "Motion"], favorite: true)
        // A matching title and a longer tag aren't matches for a tag filter.
        let crowd = try item("Cafe", 3, ["Cafeteria"], favorite: true)
        let original = SoundShelfSearch([rain, street, crowd])
        let selected = try XCTUnwrap(original.displayTag(matching: "café"))
        XCTAssertEqual(selected, "CAFÉ")
        XCTAssertEqual(original.results(query: "", favorites: false, tag: selected, sort: .shortest),
                       [rain, street])

        let afterRemoval = SoundShelfSearch([street, crowd])
        XCTAssertEqual(afterRemoval.displayTag(matching: selected), "Cafe")
        XCTAssertEqual(afterRemoval.results(query: "motion", favorites: true,
                                           tag: selected, sort: .recent), [street])

        let edited = try street.editing(title: street.title, tags: ["Motion"], favorite: true)
        let afterEdit = SoundShelfSearch([edited, crowd])
        XCTAssertNil(afterEdit.displayTag(matching: selected))
        XCTAssertTrue(afterEdit.results(query: "", favorites: false, tag: selected, sort: .recent).isEmpty)
    }
}
