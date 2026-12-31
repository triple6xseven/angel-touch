// SPDX-License-Identifier: MIT
import XCTest

final class AudioFileInteractions: XCTestCase {
    @MainActor
    private func start(russian: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--soundfile", "-AppleLanguages", russian ? "(ru)" : "(en)",
                               "-AppleLocale", russian ? "ru_RU" : "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["file.mount"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func evidence(_ app: XCUIApplication, _ name: String) {
        let photo = XCTAttachment(screenshot: app.screenshot())
        photo.name = name
        photo.lifetime = .keepAlways
        add(photo)
    }

    @MainActor
    private func wait(_ app: XCUIApplication, _ key: String, timeout: TimeInterval = 30) {
        let match = NSPredicate(format: "identifier IN %@", [key, "file.failure", "audio.extract.issue"])
        let element = app.descendants(matching: .any).matching(match).firstMatch
        guard element.waitForExistence(timeout: timeout) else {
            evidence(app, "Missing " + key)
            XCTFail("Missing \(key). \(app.debugDescription.prefix(2000))")
            return
        }
        if element.identifier != key {
            evidence(app, "Audio file failure")
            XCTFail("\(element.identifier) \(element.label)")
        }
    }

    @MainActor
    private func mount(_ app: XCUIApplication) {
        app.buttons["file.mount"].tap()
        wait(app, "file.mix", timeout: 95)
    }

    @MainActor
    private func discard(_ app: XCUIApplication) {
        XCTAssertEqual(app.staticTexts["file.edits"].label, "Commits 0")
        app.buttons["file.discard"].tap()
        wait(app, "file.cleaned")
    }

    @MainActor
    func testNativeFilesAndSourceHashes() {
        let app = start()
        app.buttons["file.smoke"].tap()
        wait(app, "file.receipt", timeout: 180)
        let report = app.staticTexts["file.receipt"].label
        print("[Audio files] \(report)")
        XCTAssertTrue(report.hasPrefix("Verified 2 AAC tracks"))
        XCTAssertTrue(report.contains("SHA-256 unchanged"))
        evidence(app, "Independent media verification")
    }

    @MainActor
    func testChooseSecondTrackFromKeyboardAndChangeFormat() {
        let app = start()
        mount(app)
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.tap()
        let active = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Active"), object: keyboard)
        XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 5), .completed)
        app.typeKey("e", modifierFlags: .shift)
        wait(app, "audio.extract.track")
        app.buttons["audio.extract.track"].tap()
        let second = app.buttons["audio.extract.choose.2"]
        if second.waitForExistence(timeout: 3) { second.tap() }
        else { app.buttons["Track 2"].tap() }
        XCTAssertTrue(app.staticTexts["audio.extract.specs"].label.contains("2.00 s"))
        evidence(app, "Second original track selected")
        app.buttons["audio.extract.start"].tap()
        wait(app, "audio.extract.verified")
        XCTAssertEqual(app.staticTexts["audio.extract.filename"].label, "Angel-Track-2.m4a")
        XCTAssertTrue(app.buttons["audio.extract.share"].isHittable)
        XCTAssertTrue(app.buttons["audio.extract.listen"].isHittable)
        XCTAssertTrue(app.buttons["audio.extract.save"].isHittable)
        app.buttons["audio.extract.another"].tap()
        app.buttons["audio.extract.wav"].tap()
        app.buttons["audio.extract.start"].tap()
        wait(app, "audio.extract.verified")
        XCTAssertEqual(app.staticTexts["audio.extract.filename"].label, "Angel-Track-2.wav")
        evidence(app, "Verified WAV and file actions")
        app.buttons["audio.extract.close"].tap()
        XCTAssertTrue(app.buttons["audio.extract.close"].waitForNonExistence(timeout: 8))
        discard(app)
    }

    @MainActor
    func testRussianMixerOpensSystemShareWithoutSending() {
        let app = start(russian: true)
        mount(app)
        app.buttons["file.mix"].tap()
        let extract = app.buttons["audio.mix.extract"]
        XCTAssertTrue(extract.waitForExistence(timeout: 8))
        XCTAssertEqual(extract.label, "Извлечь исходное аудио")
        extract.tap()
        wait(app, "audio.extract.track")
        app.buttons["audio.extract.start"].tap()
        wait(app, "audio.extract.verified")
        let share = app.buttons["audio.extract.share"]
        XCTAssertEqual(share.label, "Поделиться аудио")
        share.tap()
        let system = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier IN %@ OR label IN %@",
            ["ActivityListView", "com.apple.UIKit.activity.CopyToPasteboard", "com.apple.UIKit.activity.SaveToFiles"],
            ["Скопировать", "Копировать", "Сохранить в Файлы", "Copy"])).firstMatch
        XCTAssertTrue(system.waitForExistence(timeout: 12))
        evidence(app, "iPad share sheet with no recipient selected")
        // Dismiss by tapping the backdrop. Never activate a share target.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.06)).tap()
        XCTAssertTrue(system.waitForNonExistence(timeout: 6))
        if app.buttons["audio.extract.close"].exists { app.buttons["audio.extract.close"].tap() }
        if app.buttons["audio.mix.cancel"].waitForExistence(timeout: 3) { app.buttons["audio.mix.cancel"].tap() }
        XCTAssertTrue(app.buttons["file.discard"].waitForExistence(timeout: 5))
        discard(app)
    }
}
