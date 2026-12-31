// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundTagNamingTests: XCTestCase {
    func testPrefersAnEmbeddedTitleWithoutChangingTheTag() throws {
        let tags = MediaTagFields(title: "  Кли́п 🎚️  ", artist: "作者")
        XCTAssertEqual(try SoundShelf.suggestedName(for: tags, source: "Voice", suffix: "Tags"), "Кли́п 🎚️")
        XCTAssertEqual(tags.title, "  Кли́п 🎚️  ")
        XCTAssertEqual(tags.artist, "作者")
    }

    func testModifyingOnlyArtistOrClearingTitleDistinguishesTheCopy() throws {
        for title in ["", "  ", "Voice", "voice", "Ｖｏｉｃｅ"] {
            let tags = MediaTagFields(title: title, artist: "作者")
            XCTAssertEqual(try SoundShelf.suggestedName(for: tags, source: "Voice", suffix: "Tags"), "Voice · Tags")
        }
    }

    func testNeverTruncateTheActualTagOrExposeHiddenControls() throws {
        let base = String(repeating: "🎼", count: 80)
        for tag in [String(repeating: "é", count: 81), "\u{202e}mix", "x\u{200b}", "A\nB"] {
            let result = try SoundShelf.suggestedName(for: .init(title: tag), source: base, suffix: "Теги")
            XCTAssertTrue(result.hasSuffix(" · Теги"))
            XCTAssertEqual(result.count, 80)
            XCTAssertEqual(try SoundShelf.title(result), result)
        }
    }

    func testFallbackForUnsafeExternalLabelsAndExcessiveGraphemeBytes() throws {
        let huge = "A" + String(repeating: "\u{301}", count: 800)
        for source in ["\u{202E}name", "", huge] {
            XCTAssertEqual(try SoundShelf.suggestedName(for: .init(), source: source, suffix: "Tags"), "Tags")
        }
        XCTAssertThrowsError(try SoundShelf.suggestedName(for: .init(), source: "X", suffix: "\u{200b}"))
    }

    func testProjectAndLibraryFormatsAreResolvedThroughTheSameReader() throws {
        for ext in ["wav", "wave", "m4a", "aac", "mp3", "flac", "caf", "aiff", "mov", "mp4"] {
            let item = try SoundShelf.Item(id: UUID(), title: "title.jpg", duration: 1, bytes: 176,
                                           fileExtension: ext, digest: Data(repeating: 3, count: 32))
            let format = MediaTagFormat(filename: item.filename, kind: .audio)
            let expected: MediaTagFormat? = ext == "m4a" ? .movie : ["wav", "wave"].contains(ext) ? .wave : nil
            XCTAssertEqual(format, expected)
        }
    }
}
