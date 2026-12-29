// SPDX-License-Identifier: MIT
import XCTest

final class MediaDetailsInteractions: XCTestCase {
    @MainActor
    private func open(_ kind: String, ru: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--media-details", "-AppleLanguages", ru ? "(ru)" : "(en)",
                               "-AppleLocale", ru ? "ru_RU" : "en_US"]
        app.launch()
        let button = app.buttons["details." + kind]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        button.tap()
        if kind != "smoke" {
            wait(app, "details.discard", timeout: 80)
            let keyboard = app.buttons["timeline.keyboard"]
            keyboard.tap()
            let active = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", ru ? "Включено" : "Active"),
                                                   object: keyboard)
            XCTAssertEqual(XCTWaiter.wait(for: [active], timeout: 6), .completed, keyboard.debugDescription)
            app.typeKey("d", modifierFlags: .shift)
            wait(app, "tags.filename")
        }
        return app
    }

    @MainActor
    private func wait(_ app: XCUIApplication, _ key: String, timeout: TimeInterval = 20) {
        let options = NSPredicate(format: "identifier IN %@", [key, "details.failure", "tags.problem"])
        let item = app.descendants(matching: .any).matching(options).firstMatch
        guard item.waitForExistence(timeout: timeout) else {
            XCTFail("Missing \(key). \(app.debugDescription.prefix(2100))")
            return
        }
        XCTAssertEqual(item.identifier, key, item.label)
    }

    @MainActor
    private func evidence(_ app: XCUIApplication, _ name: String) {
        let photo = XCTAttachment(screenshot: app.screenshot())
        photo.name = name
        photo.lifetime = .keepAlways
        add(photo)
    }

    @MainActor
    private func close(_ app: XCUIApplication) {
        app.buttons["tags.close"].tap()
        XCTAssertTrue(app.buttons["tags.close"].waitForNonExistence(timeout: 8))
        app.buttons["details.discard"].tap()
        wait(app, "details.receipt")
        XCTAssertEqual(app.staticTexts["details.receipt"].label, "Synthetic original unchanged")
    }

    @MainActor
    func testNativeDecodedMediaAndSourceProtection() {
        let app = open("smoke")
        wait(app, "details.receipt", timeout: 180)
        let result = app.staticTexts["details.receipt"].label
        print("[Tag verification] \(result)")
        XCTAssertTrue(result.hasPrefix("JPEG + WAV + MP4 + M4A verified"))
        XCTAssertTrue(result.contains("decoded media and originals identical"))
    }

    @MainActor
    func testOpenFromHardwareKeyboardReviewAndCopy() {
        let app = open("wav")
        app.buttons["tags.section.edit"].tap()
        let field = app.textFields["tags.field.title"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("Session 1")
        app.buttons["tags.section.review"].tap()
        wait(app, "tags.after.title")
        evidence(app, "Review original and new title")
        app.buttons["tags.create"].tap()
        wait(app, "tags.ready")
        XCTAssertTrue(app.buttons["tags.save"].isHittable)
        XCTAssertTrue(app.buttons["tags.share"].isHittable)
        evidence(app, "Verified copy and explicit file actions")
        close(app)
    }

    @MainActor
    func testRussianPhotoLocationWarningAndByteLimit() {
        let app = open("jpg", ru: true)
        wait(app, "tags.location")
        XCTAssertEqual(app.buttons["tags.section.edit"].label, "Правка тегов")
        app.buttons["tags.section.edit"].tap()
        let field = app.textFields["tags.field.title"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText(String(repeating: "W", count: 65))
        wait(app, "tags.invalid.title")
        app.buttons["tags.section.review"].tap()
        wait(app, "tags.create")
        XCTAssertFalse(app.buttons["tags.create"].isEnabled)
        app.buttons["tags.section.edit"].tap()
        app.buttons["tags.restore.title"].tap()
        XCTAssertFalse(app.buttons["tags.restore.title"].exists)
        close(app)
    }

    @MainActor
    func testUnsupportedPhotoNeverOffersWriteAction() {
        let app = open("png")
        wait(app, "tags.readonly")
        XCTAssertFalse(app.buttons["tags.section.edit"].exists)
        XCTAssertFalse(app.buttons["tags.create"].exists)
        evidence(app, "Read only original")
        close(app)
    }
}
