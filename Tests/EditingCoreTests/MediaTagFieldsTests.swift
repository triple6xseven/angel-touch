// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MediaTagFieldsTests: XCTestCase {
    func testUTF8LimitsAndUnambiguousValues() throws {
        var tags = MediaTagFields(title: String(repeating: "Я", count: 200),
                                  comment: String(repeating: "🎥", count: 500))
        XCTAssertTrue(tags.isValid)
        tags[.title] += "X"
        XCTAssertEqual(tags.invalidFields(in: .wave), [.title])
        tags[.title] = ""
        tags[.comment] += "!"
        XCTAssertEqual(tags.invalidFields(in: .movie), [.comment])
        for unsafe in ["\u{0}", "\n", "\u{202e}", "\u{2028}", "\u{85}", "\u{200b}", "\u{2069}"] {
            XCTAssertFalse(MediaTagFields(title: "x" + unsafe + "y").isValid)
        }
        XCTAssertTrue(MediaTagFields(title: "Клип 🎬", artist: "👩‍🎤", album: "A & B").isValid)
    }

    func testIPTCFieldsAndUnchangedOriginals() throws {
        var draft = MediaTagFields(title: String(repeating: "Я", count: 32),
                                   artist: String(repeating: "A", count: 32),
                                   copyright: String(repeating: "B", count: 128))
        let original = draft
        XCTAssertTrue(draft.invalidFields(in: .jpeg).isEmpty)
        draft[.title] += "X"
        draft.artist += "X"
        draft.copyright += "X"
        draft.album = "audio only"
        XCTAssertEqual(draft.invalidFields(in: .jpeg), [.title, .artist, .album, .copyright])
        XCTAssertTrue(draft.invalidFields(in: .movie).isEmpty)
        XCTAssertEqual(draft.changes(from: original), [.title, .artist, .album, .copyright])
        draft = original
        draft.title = ""
        XCTAssertEqual(draft.changes(from: original), [.title])
        XCTAssertFalse(original.title.isEmpty)
    }

    func testByteExactChangesAndFileSelection() {
        let nfc = MediaTagFields(title: "\u{e9}")
        let nfd = MediaTagFields(title: "e\u{301}")
        XCTAssertEqual(nfc.changes(from: nfd), [.title])
        XCTAssertNotEqual(nfc, nfd)
        XCTAssertEqual(MediaTagFormat(filename: "Clip.MP4", kind: .video), .movie)
        XCTAssertEqual(MediaTagFormat(filename: "Файл.M4A", kind: .audio), .movie)
        XCTAssertEqual(MediaTagFormat(filename: "IMG.JPEG", kind: .image), .jpeg)
        XCTAssertEqual(MediaTagFormat(filename: "x.WaV", kind: .audio), .wave)
        XCTAssertNil(MediaTagFormat(filename: "x.mov", kind: .video))
        XCTAssertNil(MediaTagFormat(filename: "x.m4a", kind: .image))
        XCTAssertNil(MediaTagFormat(filename: "x.heic", kind: .image))
        XCTAssertNil(MediaTagFormat(filename: "x.wav.mp3", kind: .audio))
    }

    func testCommandIsEditableAndDoesNotStealExistingAssignments() throws {
        let shortcut = try TimelineShortcut("d", .shift)
        var keys = TimelineKeyboard()
        XCTAssertEqual(keys.command(for: shortcut), .mediaDetails)
        try keys.set(shortcut, for: .clipList, replace: true)
        let saved = try TimelineKeyboard(saved: keys.encoded())
        XCTAssertNil(saved[.mediaDetails])
        XCTAssertEqual(saved.command(for: shortcut), .clipList)
        XCTAssertEqual(saved.command(for: try TimelineShortcut("d")), .finishSelecting)
    }
}
