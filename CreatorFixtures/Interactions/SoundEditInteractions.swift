// SPDX-License-Identifier: MIT
import XCTest

final class SoundEditInteractions: XCTestCase {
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
    private func wait(_ app: XCUIApplication, _ key: String, timeout: TimeInterval = 30,
                      file: StaticString = #filePath, line: UInt = #line) {
        let issues = ["fixture.shelf.failure", "sound.error", "sound.player.error", "sound.copy.issue", "soundEdit.error"]
        let match = NSPredicate(format: "identifier IN %@", [key] + issues)
        let element = app.descendants(matching: .any).matching(match).firstMatch
        guard element.waitForExistence(timeout: timeout), element.identifier == key else {
            capture(app, "Could not reach " + key)
            XCTFail("Missing \(key). \(element.exists ? element.label : String(app.debugDescription.prefix(2000)))",
                    file: file, line: line)
            return
        }
    }

    @MainActor
    private func open(_ app: XCUIApplication, russian: Bool = false) {
        app.buttons["fixture.shelf.seed"].tap()
        wait(app, "fixture.shelf.checked")
        app.buttons["fixture.shelf.open"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.more.'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        row.tap()
        let process = app.buttons["sound.menu.process"]
        if process.waitForExistence(timeout: 3) { process.tap() }
        else { app.buttons[russian ? "Редактор звука и эквалайзер" : "Edit audio and EQ"].tap() }
        wait(app, "soundEdit.mode.keep")
    }

    @MainActor
    func testNativeWaveEditCopies() {
        let app = start()
        app.buttons["fixture.shelf.editAudio"].tap()
        wait(app, "fixture.shelf.checked", timeout: 180)
        let message = app.staticTexts["fixture.shelf.checked"].label
        print("[Audio editor] \(message)")
        XCTAssertTrue(message.hasPrefix("10 exact WAV edits"))
        XCTAssertTrue(message.contains("originals unchanged"))
        capture(app, "Decoded sample verification")
    }

    @MainActor
    func testKeepExactPartAndSaveIndependently() {
        let app = start()
        open(app)
        let start = app.buttons["soundEdit.start.value"]
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        start.tap()
        let field = app.textFields["soundEdit.number"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        app.buttons["soundEdit.number.clear"].tap()
        field.tap()
        field.typeText("1")
        app.buttons["soundEdit.number.done"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 8))
        app.buttons["soundEdit.start.plus"].tap()
        app.buttons["soundEdit.tab.save"].tap()
        wait(app, "soundEdit.frames")
        XCTAssertTrue(app.staticTexts["soundEdit.frames"].label.contains("4.9999375"))
        app.buttons["soundEdit.undo"].tap()
        XCTAssertTrue(app.staticTexts["soundEdit.frames"].label.hasPrefix("5 s"))
        app.buttons["soundEdit.redo"].tap()
        XCTAssertTrue(app.staticTexts["soundEdit.frames"].label.contains("4.9999375"))
        capture(app, "One sample frame and reversible trim")
        app.buttons["soundEdit.render"].tap()
        wait(app, "soundEdit.ready")
        XCTAssertTrue(app.staticTexts["soundEdit.actual"].label.contains("4.9999375"))
        XCTAssertTrue(app.buttons["soundEdit.share"].exists)
        XCTAssertTrue(app.buttons["soundEdit.save"].exists)
        app.buttons["sound.copy"].tap()
        XCTAssertTrue(app.alerts.buttons["Save copy"].waitForExistence(timeout: 8))
        app.alerts.buttons["Save copy"].tap()
        wait(app, "sound.browse")
        wait(app, "soundEdit.saved")
        app.buttons["soundEdit.close"].tap()
        XCTAssertTrue(app.buttons["soundEdit.close"].waitForNonExistence(timeout: 8))
        XCTAssertFalse(app.alerts.buttons["Discard edits"].exists)
        let sounds = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.play.'"))
        XCTAssertTrue(sounds.element(boundBy: 1).waitForExistence(timeout: 15))
        XCTAssertEqual(sounds.count, 2)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Pulse'")).firstMatch.exists)
    }

    @MainActor
    func testSilentBoostCheckAndPausedComparison() {
        let app = start()
        open(app)
        app.buttons["soundEdit.tab.tone"].tap()
        app.buttons["soundEdit.gain.300"].tap()
        wait(app, "soundEdit.overload")
        app.buttons["soundEdit.presets"].tap()
        let speech = app.buttons["soundEdit.preset.speech"]
        if speech.waitForExistence(timeout: 2) { speech.tap() }
        else { app.buttons["Clear speech"].tap() }
        XCTAssertTrue(app.staticTexts["soundEdit.band.0.db"].label.contains("6"))
        capture(app, "Digital gain and speech EQ")
        app.buttons["soundEdit.tab.save"].tap()
        app.buttons["soundEdit.render"].tap()
        wait(app, "soundEdit.reduction")
        capture(app, "Checked peaks before sharing")
        XCTAssertFalse(app.buttons["sound.player.toggle"].exists)
        app.buttons["soundEdit.original"].tap()
        wait(app, "sound.player.toggle")
        let play = app.buttons["sound.player.toggle"]
        XCTAssertEqual(play.value as? String, "Paused")
        app.buttons["soundEdit.copy"].tap()
        XCTAssertEqual(play.value as? String, "Paused")
        app.buttons["sound.player.close"].tap()
        // A verified WAV is still temporary. Keeping it must restore the
        // exact receipt. A second, explicit discard returns to the library.
        let close = app.buttons["soundEdit.close"]
        close.tap()
        let discard = app.alerts.buttons["Discard edits"]
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(discard.waitForNonExistence(timeout: 8))
        wait(app, "soundEdit.ready")
        XCTAssertTrue(app.buttons["sound.copy"].exists)
        close.tap()
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        discard.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        wait(app, "sound.summary")
    }

    @MainActor
    func testRussianSelectionAndUnsupportedEmptyCut() {
        let app = start(russian: true)
        open(app, russian: true)
        let cut = app.buttons["soundEdit.mode.cut"]
        XCTAssertEqual(cut.label, "Вырезать")
        cut.tap()
        // Vertical movement over the waveform must remain a scroll, even
        // when starting far from the handles with a slight sideways drift.
        let wave = app.descendants(matching: .any)["soundEdit.wave"]
        XCTAssertTrue(wave.waitForExistence(timeout: 5))
        let range = wave.value as? String
        XCTAssertNotNil(range)
        let high = wave.coordinate(withNormalizedOffset: CGVector(dx: 0.26, dy: 0.18))
        let low = wave.coordinate(withNormalizedOffset: CGVector(dx: 0.27, dy: 0.85))
        high.press(forDuration: 0.2, thenDragTo: low)
        XCTAssertEqual(wave.value as? String, range)
        app.buttons["soundEdit.tab.save"].tap()
        wait(app, "soundEdit.empty")
        XCTAssertFalse(app.buttons["soundEdit.render"].exists)
        app.buttons["soundEdit.tab.region"].tap()
        XCTAssertTrue(wave.waitForExistence(timeout: 5))
        let left = wave.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.50))
        let right = wave.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.50))
        left.press(forDuration: 0.2, thenDragTo: right)
        XCTAssertNotEqual(wave.value as? String, range)
        app.buttons["soundEdit.zoom"].tap()
        capture(app, "Russian waveform with an excluded span")
        app.buttons["soundEdit.tab.save"].tap()
        wait(app, "soundEdit.render")
        app.buttons["soundEdit.render"].tap()
        wait(app, "soundEdit.ready")
        app.buttons["soundEdit.close"].tap()
        let discard = app.alerts.buttons["Сбросить правки"]
        XCTAssertTrue(discard.waitForExistence(timeout: 8))
        discard.tap()
        XCTAssertTrue(app.buttons["soundEdit.close"].waitForNonExistence(timeout: 8))
    }
}
