// SPDX-License-Identifier: MIT
import XCTest

final class SoundShelfInteractions: XCTestCase {
    @MainActor
    private func start(language: String = "en") -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["SOUND_FIXTURE_SUITE"] = UUID().uuidString
        app.launchArguments = ["--library", "-AppleLanguages", "(\(language))",
                               "-AppleLocale", language == "ru" ? "ru_RU" : "en_US"]
        app.launch()
        wait(app, "fixture.shelf.mount")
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
        let issues = ["fixture.shelf.failure", "sound.error", "sound.player.error", "sound.copy.issue",
                      "sound.edit.error", "audio.extract.issue"]
        let match = NSPredicate(format: "identifier IN %@", [key] + issues)
        let element = app.descendants(matching: .any).matching(match).firstMatch
        guard element.waitForExistence(timeout: timeout) else {
            capture(app, "Missing " + key)
            XCTFail("Missing \(key). \(app.debugDescription.prefix(2000))", file: file, line: line)
            return
        }
        if element.identifier != key {
            capture(app, "Sound library issue")
            XCTFail("\(element.identifier) \(element.label)", file: file, line: line)
        }
    }

    @MainActor
    private func row(_ app: XCUIApplication, _ key: String) -> XCUIElement {
        let item = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sound.\(key).")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 12))
        XCTAssertTrue(item.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        return item
    }

    @MainActor
    private func value(_ element: XCUIElement, _ expected: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [matches], timeout: 5), .completed,
                       "Expected \(expected), saw \(String(describing: element.value))", file: file, line: line)
    }

    @MainActor
    private func seed(_ app: XCUIApplication) {
        app.buttons["fixture.shelf.seed"].tap()
        wait(app, "fixture.shelf.checked")
        XCTAssertEqual(app.staticTexts["fixture.shelf.checked"].label, "Seeded Pulse")
    }

    @MainActor
    private func action(_ app: XCUIApplication, _ key: String, _ label: String) {
        row(app, "more").tap()
        let button = app.buttons["sound.menu." + key]
        if button.waitForExistence(timeout: 2) { button.tap() }
        else { app.buttons[label].tap() }
    }

    @MainActor
    func testLibraryOnDiskAndOriginals() {
        let app = start()
        app.buttons["fixture.shelf.smoke"].tap()
        wait(app, "fixture.shelf.checked", timeout: 120)
        let summary = app.staticTexts["fixture.shelf.checked"].label
        print("[Sound library] \(summary)")
        XCTAssertTrue(summary.hasPrefix("Shelf verified"))
        XCTAssertTrue(summary.contains("3 stale copies blocked"))
        XCTAssertTrue(summary.contains("independent project copy"))
    }

    @MainActor
    func testClipRenderPCMAndOriginals() {
        let app = start()
        app.buttons["fixture.shelf.clip"].tap()
        wait(app, "fixture.shelf.checked", timeout: 180)
        let summary = app.staticTexts["fixture.shelf.checked"].label
        print("[Clip WAV] \(summary)")
        XCTAssertTrue(summary.hasPrefix("Clip WAV verified"))
        XCTAssertTrue(summary.contains("original digests"))
    }

    @MainActor
    func testAuditionAndRepeatRegion() {
        let app = start()
        seed(app)
        app.buttons["fixture.shelf.open"].tap()
        row(app, "play").tap()
        wait(app, "sound.player.toggle")
        let play = app.buttons["sound.player.toggle"]
        value(play, "Playing")
        play.tap()
        value(play, "Paused")
        app.buttons["sound.player.back"].tap()
        app.sliders["sound.player.seek"].adjust(toNormalizedSliderPosition: 0.2)
        app.buttons["sound.player.markA"].tap()
        wait(app, "sound.player.markB")
        app.sliders["sound.player.seek"].adjust(toNormalizedSliderPosition: 0.75)
        app.buttons["sound.player.markB"].tap()
        wait(app, "sound.player.region")
        value(app.buttons["sound.player.loop"], "Repeat A–B")
        capture(app, "Auditioning a marked interval")
        app.buttons["sound.player.collapse"].tap()
        wait(app, "sound.player.expand")
        XCTAssertFalse(app.buttons["sound.player.markA"].exists)
        app.buttons["sound.player.expand"].tap()
        wait(app, "sound.player.clear")
        app.buttons["sound.player.clear"].tap()
        XCTAssertTrue(app.staticTexts["sound.player.region"].waitForNonExistence(timeout: 5))
        app.buttons["sound.player.close"].tap()
        XCTAssertTrue(play.waitForNonExistence(timeout: 5))
        XCTAssertTrue(row(app, "play").isHittable)
    }

    @MainActor
    func testLibraryPersistsAcrossRelaunchAndImportsAsOneUndoStep() {
        let app = start()
        seed(app)
        app.buttons["fixture.shelf.open"].tap()
        XCTAssertEqual(row(app, "play").label, "Pulse")
        action(app, "edit", "Library name and tags")
        wait(app, "sound.edit.tags")
        let tags = app.textFields["sound.edit.tags"]
        tags.tap()
        tags.typeText("PulseFX, Voice")
        app.switches["sound.edit.favorite"].tap()
        app.buttons["sound.edit.save"].tap()
        wait(app, "sound.favorites")
        XCTAssertTrue(app.buttons["PulseFX"].waitForExistence(timeout: 10))
        app.buttons["sound.favorites"].tap()
        XCTAssertTrue((row(app, "play").value as? String)?.contains("Favorite") == true)
        capture(app, "Indexed tags and favorites")
        app.terminate()
        app.launch()
        wait(app, "fixture.shelf.mount")
        app.buttons["fixture.shelf.mount"].tap()
        wait(app, "fixture.shelf.report")
        let report = app.staticTexts["fixture.shelf.report"]
        let original = report.label
        XCTAssertTrue(original.hasPrefix("1 clips · track 1 · start 300 · duration 600"))
        app.buttons["timeline.keyboard"].tap()
        value(app.buttons["timeline.keyboard"], "Active")
        app.typeKey("l", modifierFlags: [])
        wait(app, "sound.favorites")
        XCTAssertTrue(app.buttons["PulseFX"].waitForExistence(timeout: 10))
        XCTAssertTrue((row(app, "play").value as? String)?.contains("Favorite") == true)
        action(app, "insert", "Add to timeline")
        wait(app, "fixture.shelf.report")
        XCTAssertTrue(app.buttons["sound.close"].waitForNonExistence(timeout: 8))
        let inserted = report.label
        XCTAssertTrue(inserted.hasPrefix("2 clips · track 1 · start 900 · duration 3600"))
        XCTAssertNotEqual(inserted.suffix(36), original.suffix(36))
        app.buttons["fixture.shelf.undo"].tap()
        XCTAssertTrue(report.wait(for: \.label, toEqual: original, timeout: 5))
        XCTAssertFalse(app.buttons["fixture.shelf.undo"].isEnabled)
        app.buttons["fixture.shelf.redo"].tap()
        XCTAssertTrue(report.wait(for: \.label, toEqual: inserted, timeout: 5))
        app.buttons["fixture.shelf.discard"].tap()
        wait(app, "fixture.shelf.mount")
    }

    @MainActor
    func testUnsavedMixToLibraryAndReAddAfterRemoval() {
        let app = start()
        app.buttons["fixture.shelf.mount"].tap()
        wait(app, "fixture.shelf.mix")
        let original = app.staticTexts["fixture.shelf.report"].label
        app.buttons["fixture.shelf.mix"].tap()
        wait(app, "audio.mix.gain")
        app.sliders["audio.mix.gain"].adjust(toNormalizedSliderPosition: 0.5)
        XCTAssertTrue(app.buttons["audio.mix.apply"].isEnabled)
        app.buttons["audio.mix.export"].tap()
        wait(app, "audio.clip.start")
        app.buttons["audio.clip.start"].tap()
        wait(app, "audio.extract.verified", timeout: 90)
        XCTAssertEqual(app.staticTexts["audio.extract.filename"].label, "Angel-Clip.wav")
        XCTAssertTrue(app.buttons["audio.extract.share"].isHittable)
        capture(app, "Verified clip render with file actions")
        for attempt in 0..<2 {
            wait(app, "sound.copy")
            app.buttons["sound.copy"].tap()
            XCTAssertTrue(app.alerts.buttons["Save copy"].waitForExistence(timeout: 8))
            app.alerts.buttons["Save copy"].tap()
            wait(app, "sound.browse")
            if attempt == 0 {
                app.buttons["sound.browse"].tap()
                XCTAssertEqual(row(app, "play").label, "Clip audio")
                action(app, "remove", "Remove from library")
                app.alerts.buttons["Remove copy"].tap()
                wait(app, "sound.empty")
                app.buttons["sound.close"].tap()
            }
        }
        app.buttons["audio.extract.close"].tap()
        wait(app, "audio.mix.cancel")
        XCTAssertTrue(app.buttons["audio.mix.apply"].isEnabled)
        app.buttons["audio.mix.cancel"].tap()
        wait(app, "fixture.shelf.report")
        XCTAssertEqual(app.staticTexts["fixture.shelf.report"].label, original)
        XCTAssertFalse(app.buttons["fixture.shelf.undo"].isEnabled)
        app.buttons["fixture.shelf.discard"].tap()
        wait(app, "fixture.shelf.mount")
    }

    @MainActor
    func testRussianEmptyLibrary() {
        let app = start(language: "ru")
        app.buttons["fixture.shelf.open"].tap()
        wait(app, "sound.empty")
        XCTAssertEqual(app.buttons["sound.import"].label, "Импортировать аудио")
        XCTAssertEqual(app.buttons["sound.close"].label, "Закрыть")
        XCTAssertFalse(app.buttons["sound.cancel"].exists)
        capture(app, "Russian empty library")
    }
}
