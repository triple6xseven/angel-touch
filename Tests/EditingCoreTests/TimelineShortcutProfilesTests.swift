// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TimelineShortcutProfilesTests: XCTestCase {
    private typealias Library = TimelineShortcutProfiles
    private typealias Profile = TimelineShortcutProfiles.Profile

    private func folder() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func edited() throws -> TimelineKeyboard {
        var keyboard = TimelineKeyboard()
        try keyboard.set(nil, for: .markIn)
        try keyboard.set(TimelineShortcut("8", [.shift, .control]), for: .find)
        return keyboard
    }

    func testCompactRoundTripAndOrderedDifferencesIncludeRemovedKeys() throws {
        let keyboard = try edited()
        let profile = try Profile(name: "  Монтаж   B  ", layout: keyboard)
        XCTAssertEqual(profile.name, "Монтаж B")
        let bytes = try profile.json()
        XCTAssertLessThanOrEqual(bytes.count, Library.maximumProfileBytes)
        let decoded = try Profile(json: bytes)
        XCTAssertEqual(decoded, profile)
        XCTAssertEqual(try decoded.json(), bytes)
        XCTAssertNil(decoded.layout[.markIn])
        let changes = Library.changes(from: TimelineKeyboard(), to: decoded.layout)
        XCTAssertEqual(changes.map(\.command), [.markIn, .find])
        XCTAssertNil(changes.first?.after)
        XCTAssertEqual(changes.last?.before, TimelineKeyboard()[.find])
        XCTAssertEqual(changes.last?.after, keyboard[.find])
        XCTAssertTrue(Library.changes(from: keyboard, to: keyboard).isEmpty)
    }

    func testNameLimitsAndCaseFoldedDuplicateProtection() throws {
        let keyboard = TimelineKeyboard()
        let limit = String(repeating: "я", count: Library.maximumNameLength)
        XCTAssertNoThrow(try Profile(name: limit, layout: keyboard))
        for bad in ["", "  ", "\n", "A\tB", "A\nB", ".", "..", "../Keys", "A\\B", "x:y",
                    "A\u{202E}txt", "a\u{0}b", limit + "я", String(repeating: "🇪🇸", count: 25)] {
            XCTAssertThrowsError(try Profile(name: bad, layout: keyboard), "Bad name \(bad.debugDescription)")
        }
        var library = Library()
        try library.add(Profile(name: "Тест Café", layout: keyboard))
        XCTAssertThrowsError(try library.add(Profile(name: "ТЕСТ   Cafe\u{301}", layout: edited()))) {
            XCTAssertEqual($0 as? Library.Issue, .duplicateName)
        }
        XCTAssertEqual(library.profiles.count, 1)
        XCTAssertEqual(library.profiles.first?.layout, keyboard)
    }

    func testFullLibraryAndDeletionRequireExactSnapshot() throws {
        var library = Library()
        for index in 0..<Library.maximumProfiles {
            try library.add(Profile(name: "Mix \(index)", layout: TimelineKeyboard()))
        }
        let extra = try Profile(name: "Extra", layout: edited())
        XCTAssertThrowsError(try library.add(extra)) {
            XCTAssertEqual($0 as? Library.Issue, .full)
        }
        let first = try XCTUnwrap(library.profiles.first)
        let replacement = try Profile(name: first.name, layout: edited())
        XCTAssertThrowsError(try library.remove(replacement))
        try library.remove(first)
        try library.add(extra)
        XCTAssertEqual(library.profiles.count, Library.maximumProfiles)
        XCTAssertThrowsError(try library.remove(first))
    }

    func testMalformedAndAmbiguousTransfersNeverBecomeShortcuts() throws {
        let profile = try Profile(name: "Editor", layout: TimelineKeyboard())
        let good = try profile.json()
        let text = String(decoding: good, as: UTF8.self)
        for data in [Data(), Data([0xff, 0x00]), Data("{}".utf8), Data("[]".utf8),
                     Data(good.dropLast()), good + Data("false".utf8),
                     Data(repeating: 65, count: Library.maximumProfileBytes + 1),
                     Data(text.replacingOccurrences(of: #""name":"Editor""#,
                                                    with: #""name":"Editor","name":"Other""#).utf8),
                     Data(text.replacingOccurrences(of: #""name":"Editor""#,
                                                    with: #""name":"Editor","url":"file:///x""#).utf8),
                     Data(text.replacingOccurrences(of: #""version":1"#, with: #""version":9"#).utf8),
                     Data(text.replacingOccurrences(of: #""playPause":"#, with: #""unknown":"#).utf8),
                     Data(text.replacingOccurrences(of: #""markIn":"#, with: #""markOut":"#).utf8)] {
            XCTAssertNotEqual(data, good)
            XCTAssertThrowsError(try Profile(json: data))
        }
        XCTAssertThrowsError(try Profile(json: TimelineKeyboard().encoded()))
    }

    func testReservedOrConflictingAssignmentsFailOnImport() throws {
        let good = try Profile(name: "Edit", layout: TimelineKeyboard()).json()
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        var map = try XCTUnwrap(envelope["layout"] as? [String: Any])
        var keys = try XCTUnwrap(map["keys"] as? [String: Any])
        for bad in [["key": "h", "modifiers": 8] as [String: Any],
                    ["key": "o", "modifiers": 0], ["key": "fake", "modifiers": 0],
                    ["key": "a", "modifiers": 32], ["key": "i", "modifiers": 0, "exec": true]] {
            keys["markIn"] = bad
            map["keys"] = keys
            envelope["layout"] = map
            let bytes = try JSONSerialization.data(withJSONObject: envelope,
                                                    options: [.sortedKeys, .withoutEscapingSlashes])
            XCTAssertThrowsError(try Profile(json: bytes))
        }
    }

    func testPersistentSwapRollbackAndStaleWriters() throws {
        let file = try folder().appendingPathComponent("Library.json")
        var library = try Library.load(from: file)
        let stale = library
        let live = TimelineKeyboard()
        let next = try edited()
        try library.add(Profile(name: "Studio", layout: next))
        try library.write(to: file, replacing: stale)
        XCTAssertThrowsError(try stale.write(to: file, replacing: stale))
        XCTAssertThrowsError(try library.install(next, replacing: live, at: file) { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertNil(library.previous)
        XCTAssertEqual(try Library.load(from: file), library)
        var active = live
        try library.install(next, replacing: active, at: file) { active = $0 }
        XCTAssertEqual(active, next)
        var restored = try Library.load(from: file)
        XCTAssertEqual(restored.previous, live)
        let undo = try XCTUnwrap(restored.previous)
        try restored.install(undo, replacing: active, at: file) { active = $0 }
        XCTAssertEqual(active, live)
        XCTAssertEqual(try Library.load(from: file).previous, next)
    }

    func testRejectsDirectorySymbolicLinkHardLinkRemoteAndOversizedInput() throws {
        let root = try folder()
        let regular = root.appendingPathComponent("Valid.json")
        let profile = try Profile(name: "Studio", layout: edited())
        try profile.json().write(to: regular)
        XCTAssertEqual(try Profile.read(from: regular), profile)
        XCTAssertThrowsError(try Profile.read(from: root))
        let remote = try XCTUnwrap(URL(string: "https://example.invalid/layout.json"))
        XCTAssertThrowsError(try Profile.read(from: remote))
        let link = root.appendingPathComponent("Alias.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: regular)
        XCTAssertThrowsError(try Profile.read(from: link))
        XCTAssertThrowsError(try Library().write(to: link, replacing: Library()))
        XCTAssertEqual(try Profile.read(from: regular), profile)
        let hard = root.appendingPathComponent("Hard.json")
        try FileManager.default.linkItem(at: regular, to: hard)
        XCTAssertThrowsError(try Profile.read(from: hard))
        let oversized = root.appendingPathComponent("Large.json")
        try Data(repeating: 32, count: Library.maximumProfileBytes + 1).write(to: oversized)
        XCTAssertThrowsError(try Profile.read(from: oversized))
    }

    func testFormattingIsNotAConstraintButEscapedDuplicateFieldsAreRejected() throws {
        let profile = try Profile(name: "Public Mix", layout: edited())
        let raw = try profile.json()
        let object = try JSONSerialization.jsonObject(with: raw)
        let pretty = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        XCTAssertEqual(try Profile(json: pretty), profile)
        let text = String(decoding: raw, as: UTF8.self)
        let duplicate = text.replacingOccurrences(of: #""name":"Public Mix""#,
            with: #""name":"Public Mix","n\u0061me":"Other""#)
        XCTAssertThrowsError(try Profile(json: Data(duplicate.utf8)))
        XCTAssertThrowsError(try Profile(json: XCTUnwrap(duplicate.data(using: .utf16LittleEndian))))
    }

    func testDamagedExistingLibraryIsPreserved() throws {
        let root = try folder()
        let file = root.appendingPathComponent("Library.json")
        let damaged = Data(#"{"profiles":[],"version":100}"#.utf8)
        try damaged.write(to: file)
        XCTAssertThrowsError(try Library.load(from: file))
        XCTAssertThrowsError(try Library().write(to: file, replacing: Library()))
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }
}
