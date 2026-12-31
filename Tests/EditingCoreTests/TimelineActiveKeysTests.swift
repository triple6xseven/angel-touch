// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TimelineActiveKeysTests: XCTestCase {
    private typealias ActiveKeys = TimelineShortcutProfiles.ActiveKeys

    private func testFile() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("TimelineKeys-v1.json")
    }

    private func edit(_ command: TimelineCommand = .timecode) throws -> TimelineKeyboard {
        var next = TimelineKeyboard()
        try next.set(nil, for: command)
        return next
    }

    func testOpeningMissingSettingsDoesNotWriteAndTwoWindowsCannotOverwriteOneAnother() throws {
        let file = try testFile()
        let first = try ActiveKeys(file: file)
        let second = try ActiveKeys(file: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(first.needsRecovery)
        let saved = try first.saving(edit())
        let oldBytes = try Data(contentsOf: file)
        XCTAssertThrowsError(try second.saving(edit(.addMarker))) {
            XCTAssertEqual($0 as? TimelineShortcutProfiles.Issue, .stale)
        }
        XCTAssertEqual(try Data(contentsOf: file), oldBytes)
        XCTAssertEqual(try ActiveKeys(file: file).layout, saved.layout)
        XCTAssertNil(saved.layout[.timecode])
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try saved.saving(edit(.addMarker)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testStaleReassignmentCannotTakeGFromNewOwnerOrResetTheirChanges() throws {
        let file = try testFile()
        let initial = try ActiveKeys(file: file)
        let g = try TimelineShortcut("g")
        var proposed = initial.layout
        XCTAssertThrowsError(try proposed.set(g, for: .clipList)) {
            XCTAssertEqual($0 as? TimelineKeyboard.Issue, .conflict(.timecode))
        }
        var concurrent = initial.layout
        try concurrent.set(g, for: .addMarker, replace: true)
        let current = try initial.saving(concurrent)
        try proposed.set(g, for: .clipList, replace: true)
        XCTAssertThrowsError(try initial.saving(proposed))
        XCTAssertThrowsError(try initial.saving(TimelineKeyboard()))
        XCTAssertEqual(try ActiveKeys(file: file).layout.command(for: g), .addMarker)
        XCTAssertEqual(try current.saving(proposed).layout.command(for: g), .clipList)
    }

    func testFutureOrAmbiguousFilesArePreservedUntilExplicitRecovery() throws {
        for contents in [#"{"version":99,"keys":{}}"#, "broken",
                         #"{"keys":{},"version":1,"extra":true}"#,
                         #"{"version":1,"keys":{},"ke\u0079s":{}}"#] {
            let file = try testFile()
            let data = Data(contents.utf8)
            try data.write(to: file)
            let opened = try ActiveKeys(file: file)
            XCTAssertTrue(opened.needsRecovery)
            XCTAssertEqual(opened.layout, TimelineKeyboard())
            XCTAssertThrowsError(try opened.saving(edit()))
            XCTAssertEqual(try Data(contentsOf: file), data)
            let recovered = try opened.recoverDefaults()
            XCTAssertFalse(recovered.needsRecovery)
            XCTAssertEqual(try TimelineKeyboard(saved: Data(contentsOf: file)), TimelineKeyboard())
            let others = try FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(),
                                                                     includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent != file.lastPathComponent }
            XCTAssertEqual(others.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(others.first)), data)
            XCTAssertThrowsError(try opened.recoverDefaults())
            XCTAssertThrowsError(try recovered.recoverDefaults())
            XCTAssertEqual(try recovered.saving(edit()).layout, try edit())
        }
    }

    func testStaleRecoveryAndProfileApplicationDoNotReplaceNewerKeys() throws {
        let file = try testFile()
        try Data("damaged".utf8).write(to: file)
        let broken = try ActiveKeys(file: file)
        let restored = try edit()
        try restored.encoded().write(to: file)
        XCTAssertThrowsError(try broken.recoverDefaults())
        let libraryFile = file.deletingLastPathComponent().appendingPathComponent("Profiles.json")
        var library = TimelineShortcutProfiles()
        XCTAssertThrowsError(try library.install(edit(.markIn), replacing: broken.layout, at: libraryFile) {
            _ = try broken.saving($0)
        })
        XCTAssertNil(library.previous)
        XCTAssertNil(try TimelineShortcutProfiles.load(from: libraryFile).previous)
        XCTAssertEqual(try ActiveKeys(file: file).layout, restored)
    }

    func testReplacementWithAliasDirectoryOrOversizedFileCannotBeOverwritten() throws {
        let file = try testFile()
        let opened = try ActiveKeys(file: file)
        let target = file.deletingLastPathComponent().appendingPathComponent("Other.json")
        let bytes = try edit().encoded()
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        XCTAssertThrowsError(try ActiveKeys(file: file))
        XCTAssertThrowsError(try opened.saving(edit()))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.linkItem(at: target, to: file)
        XCTAssertThrowsError(try ActiveKeys(file: file))
        try FileManager.default.removeItem(at: file)
        try Data(repeating: 32, count: 16_385).write(to: file)
        XCTAssertThrowsError(try ActiveKeys(file: file))
        XCTAssertThrowsError(try ActiveKeys(file: file.deletingLastPathComponent()))
    }
}
