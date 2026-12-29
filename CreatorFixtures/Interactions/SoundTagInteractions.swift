// SPDX-License-Identifier: MIT
import XCTest

/// Each test owns a generated WAV and an independent library. A relaunch
/// deliberately reuses only that test's suite and the stored sound identities.
final class SoundTagInteractions: XCTestCase {
    private let title = "Studio24"

    @MainActor
    private func start(russian: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["SOUND_FIXTURE_SUITE"] = UUID().uuidString
        app.launchArguments = ["--library", "-AppleLanguages", russian ? "(ru)" : "(en)",
                               "-AppleLocale", russian ? "ru_RU" : "en_US"]
        app.launch()
        wait(app, "fixture.shelf.seed")
        return app
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let photo = XCTAttachment(screenshot: app.screenshot())
        photo.name = name
        photo.lifetime = .keepAlways
        add(photo)
    }

    @MainActor
    @discardableResult
    private func wait(_ app: XCUIApplication, _ key: String, timeout: TimeInterval = 30,
                      file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let issues = ["fixture.shelf.failure", "sound.error", "sound.player.error", "sound.copy.issue", "tags.problem"]
        let match = NSPredicate(format: "identifier IN %@", [key] + issues)
        let element = app.descendants(matching: .any).matching(match).firstMatch
        guard element.waitForExistence(timeout: timeout), element.identifier == key else {
            capture(app, "Could not reach " + key)
            XCTFail("Missing \(key). \(element.exists ? element.label : String(app.debugDescription.prefix(2000)))",
                    file: file, line: line)
            return element
        }
        return element
    }

    @MainActor
    private func rowID(_ app: XCUIApplication, named name: String) -> String {
        let prefix = "sound.play."
        let query = NSPredicate(format: "identifier BEGINSWITH %@ AND label == %@", prefix, name)
        let row = app.buttons.matching(query).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12), "Missing \(name)")
        XCTAssertTrue(row.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        let id = String(row.identifier.dropFirst(prefix.count))
        XCTAssertNotNil(UUID(uuidString: id))
        return id
    }

    @MainActor
    private func seed(_ app: XCUIApplication) -> String {
        app.buttons["fixture.shelf.seed"].tap()
        XCTAssertEqual(wait(app, "fixture.shelf.checked").label, "Seeded Pulse")
        app.buttons["fixture.shelf.open"].tap()
        return rowID(app, named: "Pulse")
    }

    @MainActor
    private func menu(_ app: XCUIApplication, id: String, command: String, label: String) {
        // Follow the row's UUID across sorting, insertions and app restarts.
        wait(app, "sound.more." + id).tap()
        let action = app.buttons["sound.menu." + command]
        if action.waitForExistence(timeout: 2) {
            XCTAssertEqual(action.label, label)
            action.tap()
        } else {
            XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 5))
            app.buttons[label].tap()
        }
    }

    @MainActor
    private func inspect(_ app: XCUIApplication, id: String, name: String, russian: Bool = false) {
        menu(app, id: id, command: "details", label: russian ? "Метаданные файла" : "File metadata")
        let filename = wait(app, "tags.filename")
        XCTAssertTrue(filename.label.contains(name), "Expected \(name), got \(filename.label)")
        XCTAssertFalse(app.descendants(matching: .any)["tags.readonly"].exists)
    }

    @MainActor
    private func makeCopy(_ app: XCUIApplication, original: String, russian: Bool = false) {
        inspect(app, id: original, name: "Pulse", russian: russian)
        XCTAssertFalse(app.descendants(matching: .any)["tags.original.title"].exists)
        wait(app, "tags.section.edit").tap()
        let field = app.textFields["tags.field.title"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText(title)
        wait(app, "tags.section.review").tap()
        let after = wait(app, "tags.after.title")
        XCTAssertTrue(after.label.contains(title) || (after.value as? String)?.contains(title) == true)
        wait(app, "tags.create").tap()
        wait(app, "tags.ready", timeout: 90)
        wait(app, "sound.copy")
        XCTAssertFalse(app.descendants(matching: .any)["tags.kept"].exists)
    }

    @MainActor
    private func keep(_ app: XCUIApplication) {
        wait(app, "sound.copy").tap()
        let save = app.alerts.buttons["Save copy"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        XCTAssertEqual(app.alerts.textFields.firstMatch.value as? String, title)
        save.tap()
        wait(app, "sound.browse")
        wait(app, "tags.kept")
    }

    @MainActor
    private func close(_ app: XCUIApplication) {
        let close = app.buttons["tags.close"]
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        XCTAssertFalse(app.alerts.firstMatch.exists)
        wait(app, "sound.summary")
    }

    @MainActor
    func testNativeSoundTagVerification() {
        let app = start()
        wait(app, "fixture.shelf.tags").tap()
        let result = wait(app, "fixture.shelf.checked", timeout: 180).label
        print("[Sound tags] \(result)")
        XCTAssertTrue(result.hasPrefix("Sound tags verified"), result)
        XCTAssertTrue(result.contains("WAV + M4A"), result)
        XCTAssertTrue(result.contains("decoded PCM"), result)
        XCTAssertTrue(result.contains("stale edits"), result)
    }

    @MainActor
    func testKeptCopyAndOriginalRetainSeparateTitlesAcrossRelaunch() {
        let app = start()
        let original = seed(app)
        makeCopy(app, original: original)
        keep(app)
        capture(app, "Tagged WAV kept in the local library")
        close(app)
        let copy = rowID(app, named: title)
        XCTAssertNotEqual(copy, original)
        XCTAssertEqual(rowID(app, named: "Pulse"), original)

        app.terminate()
        app.launch()
        wait(app, "fixture.shelf.open").tap()
        XCTAssertEqual(rowID(app, named: title), copy)
        XCTAssertEqual(rowID(app, named: "Pulse"), original)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.play.'"))
        XCTAssertEqual(rows.count, 2)
        inspect(app, id: copy, name: title)
        let stored = wait(app, "tags.original.title")
        XCTAssertTrue(stored.label.contains(title) || (stored.value as? String)?.contains(title) == true)
        app.buttons["tags.section.edit"].tap()
        XCTAssertEqual(wait(app, "tags.field.title").value as? String, title)
        close(app)
        inspect(app, id: original, name: "Pulse")
        XCTAssertFalse(app.descendants(matching: .any)["tags.original.title"].exists)
        close(app)
    }

    @MainActor
    func testRemovingKeptCopyInNestedLibraryProtectsTheTemporaryFile() {
        let app = start()
        let original = seed(app)
        makeCopy(app, original: original)
        keep(app)
        app.buttons["sound.browse"].tap()
        let copy = rowID(app, named: title)
        XCTAssertNotEqual(copy, original)
        menu(app, id: copy, command: "remove", label: "Remove from library")
        let remove = app.alerts.buttons["Remove copy"]
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        remove.tap()
        XCTAssertTrue(app.buttons["sound.play." + copy].waitForNonExistence(timeout: 12))
        XCTAssertEqual(rowID(app, named: "Pulse"), original)
        app.buttons["sound.close"].tap()
        wait(app, "sound.copy")
        XCTAssertFalse(app.descendants(matching: .any)["tags.kept"].exists)
        app.buttons["tags.close"].tap()
        let discard = app.alerts.buttons["Discard changes"]
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(discard.waitForNonExistence(timeout: 8))
        wait(app, "tags.ready")
        // The user can keep the same verified file again without re-editing.
        keep(app)
        close(app)
        XCTAssertNotEqual(rowID(app, named: title), copy)
        XCTAssertEqual(rowID(app, named: "Pulse"), original)
    }

    @MainActor
    private func discardTemporaryCopy(russian: Bool) {
        let app = start(russian: russian)
        let original = seed(app)
        makeCopy(app, original: original, russian: russian)
        let close = app.buttons["tags.close"]
        let discard = app.alerts.buttons[russian ? "Сбросить изменения" : "Discard changes"]
        close.tap()
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        app.alerts.buttons[russian ? "Отмена" : "Cancel"].tap()
        XCTAssertTrue(discard.waitForNonExistence(timeout: 8))
        wait(app, "tags.ready")
        XCTAssertTrue(app.buttons["sound.copy"].exists)
        XCTAssertFalse(app.buttons["sound.browse"].exists)
        close.tap()
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        discard.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        XCTAssertEqual(rowID(app, named: "Pulse"), original)
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.play.'"))
        XCTAssertEqual(rows.count, 1)
        inspect(app, id: original, name: "Pulse", russian: russian)
        XCTAssertFalse(app.descendants(matching: .any)["tags.original.title"].exists)
        self.close(app)
    }

    @MainActor
    func testDiscardRequiresConfirmationAfterVerification() {
        discardTemporaryCopy(russian: false)
    }

    @MainActor
    func testRussianCancelReturnsToTemporaryCopy() {
        discardTemporaryCopy(russian: true)
    }
}
