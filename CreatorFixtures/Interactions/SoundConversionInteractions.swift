// SPDX-License-Identifier: MIT
import XCTest

final class SoundConversionInteractions: XCTestCase {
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
        let issues = ["fixture.shelf.failure", "sound.error", "sound.player.error", "sound.copy.issue", "conversion.issue"]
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
        let convert = app.buttons["sound.menu.convert"]
        if convert.waitForExistence(timeout: 3) { convert.tap() }
        else { app.buttons[russian ? "Конвертировать или сжать" : "Convert or compress"].tap() }
        wait(app, "conversion.start")
    }

    @MainActor
    func testNativeAudioProfilesAndIntegrity() {
        let app = start()
        app.buttons["fixture.shelf.convert"].tap()
        wait(app, "fixture.shelf.checked", timeout: 240)
        let value = app.staticTexts["fixture.shelf.checked"].label
        print("[Audio conversion] \(value)")
        XCTAssertTrue(value.hasPrefix("Conversion verified · WAV 4 · "))
        XCTAssertTrue(value.contains("SHA-256 unchanged"))
        // Distinguish an unavailable encoder from a verified round trip.
        // Every format offered for either probe must have passed readback.
        for rate in [48_000, 44_100] {
            for (name, maximum) in [("AAC", 5), ("ALAC", 2)] {
                let key = "\(rate) Hz \(name) "
                let verified = (1...maximum).contains { value.contains(key + "\($0) verified") }
                let unavailable = value.contains(key + "unavailable, not tested")
                XCTAssertNotEqual(verified, unavailable, "Missing or ambiguous encoder report for \(key)")
                if unavailable { print("[Audio conversion] \(key)unavailable, not tested") }
            }
        }
        capture(app, "Independent reads of each available encoding")
    }

    @MainActor
    func testCompareFromSamePositionAndSaveToLibrary() {
        let app = start()
        open(app)
        app.buttons["conversion.format.wav16"].tap()
        XCTAssertTrue(app.buttons["conversion.format.wav16"].isSelected)
        XCTAssertTrue(app.staticTexts["conversion.choice"].label.contains("16-bit"))
        app.buttons["conversion.format.wavFloat32"].tap()
        XCTAssertTrue(app.staticTexts["conversion.choice"].label.contains("32-bit float"))
        wait(app, "conversion.predictedDelta")
        capture(app, "Original and estimated sizes")
        app.buttons["conversion.start"].tap()
        wait(app, "conversion.verified", timeout: 90)
        wait(app, "conversion.actualDelta")
        XCTAssertTrue(app.staticTexts["conversion.actualDelta"].label.contains("larger"))
        XCTAssertTrue(app.staticTexts["conversion.peak"].label.contains("dBFS"))
        XCTAssertTrue(app.buttons["conversion.share"].exists)
        XCTAssertTrue(app.buttons["conversion.files"].exists)
        app.buttons["conversion.original"].tap()
        wait(app, "sound.player.toggle")
        app.buttons["sound.player.toggle"].tap()
        let play = app.buttons["sound.player.toggle"]
        XCTAssertEqual(play.value as? String, "Paused")
        let seek = app.sliders["sound.player.seek"]
        seek.adjust(toNormalizedSliderPosition: 0.4)
        let mark = app.staticTexts["sound.player.time"].firstMatch
        let parked = mark.label
        app.buttons["conversion.copy"].tap()
        XCTAssertTrue(app.buttons["conversion.copy"].isSelected)
        XCTAssertEqual(play.value as? String, "Paused")
        XCTAssertEqual(mark.label, parked)
        capture(app, "Changing audition source preserves pause and position")
        app.buttons["sound.player.close"].tap()
        app.buttons["sound.copy"].tap()
        XCTAssertTrue(app.alerts.buttons["Save copy"].waitForExistence(timeout: 8))
        app.alerts.buttons["Save copy"].tap()
        wait(app, "sound.browse")
        app.buttons["conversion.close"].tap()
        let two = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.play.'"))
        XCTAssertTrue(two.element(boundBy: 1).waitForExistence(timeout: 15))
        XCTAssertEqual(two.count, 2)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == 'Pulse'")).firstMatch.exists)
    }

    @MainActor
    func testRussianChoicesAndExplicitBackToSettings() {
        let app = start(russian: true)
        open(app, russian: true)
        XCTAssertEqual(app.buttons["conversion.start"].label, "Создать копию")
        wait(app, "conversion.estimate")
        capture(app, "Russian depth options")
        app.buttons["conversion.format.wav16"].tap()
        app.buttons["conversion.start"].tap()
        wait(app, "conversion.verified", timeout: 90)
        XCTAssertEqual(app.staticTexts["conversion.verified"].label, "Копия проверена")
        app.buttons["conversion.another"].tap()
        wait(app, "conversion.start")
        XCTAssertTrue(app.buttons["conversion.format.wav16"].isSelected)
        XCTAssertFalse(app.buttons["conversion.share"].exists)
        app.buttons["conversion.close"].tap()
        wait(app, "sound.summary")
        let recordings = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'sound.play.'"))
        XCTAssertEqual(recordings.count, 1)
    }
}
