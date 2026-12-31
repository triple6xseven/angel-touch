// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SoundShelfTests: XCTestCase {
    private typealias Item = SoundShelf.Item
    private typealias Issue = SoundShelf.Issue

    private func item(_ key: Int = 0, id: UUID = UUID(), title: String = "  Бас 🎧 ",
                      ext: String = "M4A", bytes: Int64 = 222, duration: Double = 1.0 / 3,
                      added: Date = Date(timeIntervalSinceReferenceDate: 700_000_000.123456)) throws -> Item {
        var digest = Data(repeating: 0, count: 32)
        withUnsafeBytes(of: Int64(key).littleEndian) { digest.replaceSubrange(0..<8, with: $0) }
        return try Item(id: id, title: title, duration: duration, bytes: bytes, fileExtension: ext,
                        digest: digest, added: added)
    }

    private func rejects<T>(_ reason: Issue, _ expression: @autoclosure () throws -> T,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? Issue, reason, file: file, line: line)
        }
    }

    func testTitlesAreDisplayOnlyAndPathsAreGenerated() throws {
        let copy = try item(title: " 🎼 / ../strings.wav ")
        XCTAssertEqual(copy.filename, copy.id.uuidString + ".m4a")
        XCTAssertEqual(copy.title, "🎼 / ../strings.wav")
        XCTAssertFalse(copy.filename.contains("strings"))
        for bad in ["../mp3", ".wav", "wav/", "a\u{0}c", "a\\b", "", "exe", "mp３", "json", "caf "] {
            rejects(.unsupported, try item(ext: bad))
        }
        for ext in ["mp3", "m4a", "aac", "wav", "caf", "aiff", "aif", "flac"] {
            XCTAssertTrue(try item(ext: ext.uppercased()).filename.hasSuffix("." + ext))
        }
    }

    func testNameLimitsCountGraphemesAndBoundHostileScalars() throws {
        XCTAssertEqual(try SoundShelf.title("  Cafe\u{301}\n"), "Café")
        let name = String(repeating: "🐥", count: 80)
        XCTAssertEqual(try SoundShelf.title(name), name)
        for bad in [name + "x", "\n ", "a\u{0}b", "a\nb", "\u{202e}gnos", "a\u{200b}", "\u{200d}",
                    "🇫🇷" + String(repeating: "\u{0301}", count: 2000)] {
            rejects(.invalidTitle, try SoundShelf.title(bad))
        }
        XCTAssertEqual(try SoundShelf.title("🔊 👨‍👩‍👧‍👦"), "🔊 👨‍👩‍👧‍👦")
    }

    func testTrimmingCannotHideBoundaryControlsInNamesOrTags() throws {
        for hidden in ["\u{200B}", "\u{FEFF}", "\u{202D}", "\u{061C}", "\u{2069}"] {
            for name in [hidden + "fade", "fade" + hidden, " \t" + hidden + "fade\n", "a" + hidden + "b"] {
                rejects(.invalidTitle, try SoundShelf.title(name))
                rejects(.invalidTags, try SoundShelf.tags([name]))
            }
        }
        XCTAssertEqual(try SoundShelf.tags(["  Voice\n", "\tFX  "]), ["Voice", "FX"])
        XCTAssertEqual(try SoundShelf.title(" 🎧 👨‍👧‍👦 "), "🎧 👨‍👧‍👦")
    }

    func testTagsAreNormalizedAndDeduplicatedWithoutChangingOrder() throws {
        XCTAssertEqual(try SoundShelf.tags(["  SYNTH", "Бас", "synth", "бас", "Café", "Cafe\u{301}"]),
                       ["SYNTH", "Бас", "Café"])
        XCTAssertTrue(try SoundShelf.tags([]).isEmpty)
        let limit = (1...12).map { String($0) }
        XCTAssertEqual(try SoundShelf.tags(limit), limit)
        rejects(.invalidTags, try SoundShelf.tags(limit + ["more"]))
        for bad in ["", "hi,hat", "  ", "\u{200E}", String(repeating: "a", count: 25)] {
            rejects(.invalidTags, try SoundShelf.tags([bad]))
        }
    }

    func testRevisionProtectsAnOldSnapshotEvenWhenValuesHaveBeenRestored() throws {
        let a = try item()
        let b = try a.editing(title: "Arranged", tags: ["dry", "bass"], favorite: true)
        let c = try b.editing(title: a.title, tags: [], favorite: false)
        XCTAssertNotEqual(a, c)
        XCTAssertNotEqual(a.revision, b.revision)
        XCTAssertNotEqual(b.revision, c.revision)
        XCTAssertEqual(c.id, a.id)
        XCTAssertEqual(b.filename, a.filename)
        XCTAssertEqual(c.added, a.added)
        XCTAssertEqual(b.bytes, a.bytes)
        XCTAssertEqual(c.digest, a.digest)
        XCTAssertEqual(c, try c.editing(title: c.title, tags: [], favorite: false))
        rejects(.invalidTags, try c.editing(title: "x", tags: [","], favorite: true))
        XCTAssertFalse(c.favorite)
    }

    func testCanonicalRelaunchRetainsUUIDsTagsAndExactTimestamps() throws {
        let a = try item().editing(title: "Audio · 🎙️", tags: ["Дубль", "Fav"], favorite: true)
        let encoded = try a.encoded()
        let opened = try Item(encoded: encoded)
        XCTAssertEqual(a, opened)
        XCTAssertEqual(opened.duration.bitPattern, a.duration.bitPattern)
        XCTAssertEqual(opened.added.timeIntervalSinceReferenceDate.bitPattern,
                       a.added.timeIntervalSinceReferenceDate.bitPattern)
        XCTAssertEqual(try opened.encoded(), encoded)
        let older = try item(1, added: Date(timeIntervalSinceReferenceDate: -45.125))
        XCTAssertEqual(older, try Item(encoded: older.encoded()))
    }

    func testUnsupportedWireVersionUnknownFieldsAndInvalidMediaAreRejected() throws {
        let a = try item()
        let bytes = try a.encoded()
        let text = String(decoding: bytes, as: UTF8.self)
        for corrupt in [
            text.replacingOccurrences(of: "\"version\":1", with: "\"version\":2"),
            "{\"version\":1," + String(text.dropFirst()),
            "{\"other\":\"z\"," + String(text.dropFirst()),
            text.replacingOccurrences(of: "\"suffix\":\"m4a\"", with: "\"suffix\":\"..\""),
            text.replacingOccurrences(of: "\"bytes\":222", with: "\"bytes\":0"),
            text.replacingOccurrences(of: "\"favorite\":false", with: "\"favorite\":123"),
            String(text.dropLast()), ""
        ] {
            XCTAssertNotEqual(text, corrupt)
            rejects(.corrupt, try Item(encoded: Data(corrupt.utf8)))
        }
        rejects(.corrupt, try Item(encoded: Data(repeating: 32, count: SoundShelf.maximumRecordBytes + 1)))
    }

    func testDuplicatePayloadCannotOccupyTwoSlotsOrBypassLimits() throws {
        let a = try item(1)
        let b = try item(1, title: "Different title", ext: "wav")
        let c = try item(2, id: a.id)
        let snapshot = try SoundShelf([a])
        rejects(.duplicate, try snapshot.checkAdding(b))
        rejects(.stale, try snapshot.checkAdding(c))
        rejects(.corrupt, try SoundShelf([a, b]))
        rejects(.corrupt, try SoundShelf([a, c]))
        try snapshot.checkAdding(item(2))
    }

    func testHardBoundariesOnDurationFileAndCollectionBytes() throws {
        let maximum = SoundShelf.maximumFileBytes
        rejects(.tooLarge, try item(bytes: maximum + 1))
        rejects(.unsupported, try item(bytes: 0))
        rejects(.unsupported, try item(bytes: Int64.min))
        for bad in [Double.nan, .infinity, -.infinity, 0, -0.5, 604_801] {
            rejects(.unsupported, try item(duration: bad))
        }
        rejects(.unsupported, try Item(id: UUID(), title: "A", duration: 1, bytes: 42,
                                       fileExtension: "wav", digest: Data(repeating: 1, count: 31)))
        let full = try (1...4).map { try item($0, bytes: maximum, duration: 604_800) }
        let snapshot = try SoundShelf(full)
        XCTAssertEqual(snapshot.bytes, SoundShelf.maximumBytes)
        rejects(.full, try snapshot.checkAdding(item(5, bytes: 1)))
        rejects(.corrupt, try SoundShelf(full + [item(5, bytes: 1)]))
    }

    func testItemLimitAndDeterministicNewestFirstOrdering() throws {
        let rows = try (0..<SoundShelf.maximumItems).map { try item($0, bytes: 1) }
        let snapshot = try SoundShelf(rows)
        XCTAssertEqual(snapshot.items.map(\.id), try SoundShelf(Array(rows.reversed())).items.map(\.id))
        rejects(.full, try snapshot.checkAdding(item(-1)))
        rejects(.corrupt, try SoundShelf(rows + [item(-1)]))
        let newer = try item(-1, added: Date(timeIntervalSinceReferenceDate: 800_000_000))
        XCTAssertEqual(try SoundShelf([rows[0], newer]).items.first, newer)
    }
}
