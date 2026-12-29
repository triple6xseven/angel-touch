import Foundation
import XCTest
@testable import EditingCore

final class TimelineKeyboardTests: XCTestCase {
    func testEveryCommandStartsReachableWithOneDistinctBinding() throws {
        let map = TimelineKeyboard()
        for command in TimelineCommand.allCases {
            let key = try XCTUnwrap(map[command])
            XCTAssertEqual(map.command(for: key), command)
        }
        XCTAssertEqual(map.command(for: try TimelineShortcut("I")), .markIn)
        XCTAssertEqual(map.command(for: try TimelineShortcut("o")), .markOut)
        XCTAssertEqual(map.command(for: try TimelineShortcut("m", [.shift])), .nextMarker)
        XCTAssertEqual(map.command(for: try TimelineShortcut("left")), .stepBack)
        XCTAssertEqual(map.command(for: try TimelineShortcut("f", [.command])), .find)
        XCTAssertEqual(map.command(for: try TimelineShortcut("r", [.shift])), .review)
        XCTAssertEqual(try TimelineKeyboard(saved: map.encoded()), map)
    }

    func testConflictRequiresExplicitTransferAndSettingsSurviveReload() throws {
        var map = TimelineKeyboard()
        let original = map
        let key = try XCTUnwrap(map[.toggleSnap])
        XCTAssertThrowsError(try map.set(key, for: .markClip)) {
            XCTAssertEqual($0 as? TimelineKeyboard.Issue, .conflict(.toggleSnap))
        }
        XCTAssertEqual(map, original)
        try map.set(key, for: .markClip, replace: true)
        XCTAssertNil(map[.toggleSnap])
        XCTAssertEqual(map.command(for: key), .markClip)
        try map.set(nil, for: .markClip)
        let custom = try TimelineShortcut("8", [.shift, .control])
        try map.set(custom, for: .stepForward)
        let reloaded = try TimelineKeyboard(saved: map.encoded())
        XCTAssertNil(reloaded.command(for: key))
        XCTAssertNil(reloaded[.markClip])
        XCTAssertEqual(reloaded.command(for: custom), .stepForward)
        XCTAssertEqual(reloaded, map)
        XCTAssertEqual(TimelineKeyboard(), original)
    }

    func testNewCommandDoesNotTakeAnExistingCustomShortcut() throws {
        var old = TimelineKeyboard()
        try old.set(nil, for: .review)
        try old.set(TimelineShortcut("r", .shift), for: .find)
        let saved = try TimelineKeyboard(saved: old.encoded())
        XCTAssertNil(saved[.review])
        XCTAssertEqual(saved.command(for: try TimelineShortcut("r", .shift)), .find)
    }

    func testRejectsSystemKeysAndInvalidStorage() throws {
        for input in ["", "cmd", "return", "tab", "escape", "\n", "aa", "\u{0}"] {
            XCTAssertThrowsError(try TimelineShortcut(input))
        }
        XCTAssertThrowsError(try TimelineShortcut("space", [.command]))
        XCTAssertThrowsError(try TimelineShortcut("h", [.command]))
        XCTAssertThrowsError(try TimelineShortcut("a", .init(rawValue: 32)))
        XCTAssertThrowsError(try TimelineKeyboard(saved: Data(repeating: 1, count: 32_000)))
        let encoded = try TimelineKeyboard().encoded()
        var dict = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        dict["version"] = 2
        XCTAssertThrowsError(try TimelineKeyboard(saved: JSONSerialization.data(withJSONObject: dict)))
        dict["version"] = 1
        var entries = try XCTUnwrap(dict["keys"] as? [String: Any])
        entries["markIn"] = entries["markOut"]
        dict["keys"] = entries
        XCTAssertThrowsError(try TimelineKeyboard(saved: JSONSerialization.data(withJSONObject: dict)))
        entries["markIn"] = ["key": "return", "modifiers": 0]
        dict["keys"] = entries
        XCTAssertThrowsError(try TimelineKeyboard(saved: JSONSerialization.data(withJSONObject: dict)))
    }
}
