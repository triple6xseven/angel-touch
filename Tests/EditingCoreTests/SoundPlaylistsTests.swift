// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SoundPlaylistsTests: XCTestCase {
    private func item(_ title: String, byte: UInt8) throws -> SoundShelf.Item {
        try .init(id: UUID(), title: title, duration: 1, bytes: 64, fileExtension: "wav",
                  digest: Data(repeating: byte, count: 32))
    }

    func testOrderedMembershipSurvivesReopenRenameFilterAndMissingOriginal() throws {
        let a = try item("First", byte: 1), b = try item("Second", byte: 2), c = try item("Third", byte: 3)
        var book = SoundPlaylists()
        let playlist = try book.create(name: "Driving", members: [b.id, a.id, c.id])
        let other = try book.create(name: "Editing", members: [a.id])
        try book.move(in: playlist, from: IndexSet(integer: 2), to: 0)
        try book.rename(playlist, to: "Chill")
        try book.setMembership(a.id, in: playlist, included: true) // idempotent
        let reopened = try SoundPlaylists(encoded: book.encoded())
        XCTAssertEqual(reopened, book)
        XCTAssertEqual(reopened.ordered([a, b, c], in: playlist), [c, b, a])
        XCTAssertEqual(reopened.ordered([b, a], in: playlist), [b, a])
        XCTAssertEqual(reopened[playlist]?.members, [c.id, b.id, a.id])
        XCTAssertEqual(reopened[other]?.members, [a.id])
        let renamed = try a.editing(title: "New title", tags: [], favorite: true)
        XCTAssertEqual(reopened.ordered([renamed, c, b], in: playlist), [c, b, renamed])
        var next = reopened
        try next.delete(playlist)
        XCTAssertEqual(next[other]?.members, [a.id])
    }

    func testReorderAndInvalidEditsAreAtomic() throws {
        var book = SoundPlaylists()
        let ids = (0..<5).map { _ in UUID() }
        let list = try book.create(name: "A", members: ids)
        let before = book
        XCTAssertThrowsError(try book.create(name: "a"))
        XCTAssertThrowsError(try book.create(name: "B", members: [ids[0], ids[0]]))
        XCTAssertThrowsError(try book.move(in: list, from: IndexSet(integer: 10), to: 1))
        XCTAssertThrowsError(try book.move(in: list, from: IndexSet(integer: 1), to: 7))
        XCTAssertEqual(book, before)
        try book.move(in: list, from: IndexSet([1, 3]), to: 5)
        XCTAssertEqual(book[list]?.members, [ids[0], ids[2], ids[4], ids[1], ids[3]])
        try book.setMembership(ids[2], in: list, included: false)
        XCTAssertEqual(book[list]?.members, [ids[0], ids[4], ids[1], ids[3]])
        XCTAssertThrowsError(try book.setMembership(ids[0], in: UUID(), included: true))
    }

    func testCorruptionAndBoundsAreRejectedWithoutOverwriting() throws {
        var book = SoundPlaylists()
        for i in 0..<SoundPlaylists.maximumPlaylists { try book.create(name: "List \(i)") }
        let before = book
        XCTAssertThrowsError(try book.create(name: "Overflow"))
        XCTAssertEqual(book, before)
        let data = try book.encoded()
        let invalid = Data(String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"version\":1", with: "\"version\":2").utf8)
        XCTAssertThrowsError(try SoundPlaylists(encoded: invalid))
        XCTAssertThrowsError(try SoundPlaylists(encoded: Data(repeating: 0, count: SoundPlaylists.maximumRecordBytes + 1)))
        XCTAssertThrowsError(try SoundPlaylists(encoded: Data("{}".utf8)))
        XCTAssertEqual(try SoundPlaylists(encoded: data), before)
    }
    @MainActor
    func testPersistentPreferencesReopenAndRejectOtherWindowOrCorruption() async throws {
        let suite = "Angel-Playlist-Test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = UUID(), a = UUID(), b = UUID()
        let created = try SoundPlaylistPreferences.update(Data(), defaults: defaults) {
            _ = try $0.create(name: "Drive", id: id, members: [a, b])
        }
        let secondWindow = try XCTUnwrap(UserDefaults(suiteName: suite))
        let moved = try SoundPlaylistPreferences.update(created, defaults: secondWindow) {
            try $0.move(in: id, from: IndexSet(integer: 1), to: 0)
        }
        XCTAssertThrowsError(try SoundPlaylistPreferences.update(created, defaults: defaults) {
            try $0.delete(id)
        }) { XCTAssertEqual($0 as? SoundShelf.Issue, .stale) }
        XCTAssertEqual(defaults.data(forKey: SoundPlaylistPreferences.key), moved)
        let stored = try XCTUnwrap(UserDefaults(suiteName: suite)?.data(forKey: SoundPlaylistPreferences.key))
        XCTAssertEqual(try SoundPlaylistPreferences.decode(stored)[id]?.members, [b, a])
        for corrupt in [Data(), Data([0]), Data("{}".utf8)] {
            defaults.set(corrupt, forKey: SoundPlaylistPreferences.key)
            XCTAssertThrowsError(try SoundPlaylistPreferences.update(corrupt, defaults: defaults) {
                _ = try $0.create(name: "Must not overwrite")
            }) { XCTAssertEqual($0 as? SoundShelf.Issue, .corrupt) }
            XCTAssertEqual(defaults.data(forKey: SoundPlaylistPreferences.key), corrupt)
        }
        defaults.set("wrong type", forKey: SoundPlaylistPreferences.key)
        XCTAssertThrowsError(try SoundPlaylistPreferences.update(Data(), defaults: defaults) {
            _ = try $0.create(name: "Must not overwrite")
        }) { XCTAssertEqual($0 as? SoundShelf.Issue, .corrupt) }
        XCTAssertEqual(defaults.string(forKey: SoundPlaylistPreferences.key), "wrong type")
    }

}
