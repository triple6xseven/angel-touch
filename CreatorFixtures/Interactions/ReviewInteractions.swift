// SPDX-License-Identifier: MIT
import XCTest

/// Drive the same palette, review, range and choose/seek callbacks as the
/// editor. The companion playback fixture verifies a settled native clock.
final class ReviewInteractions: XCTestCase {
    @MainActor
    private func start(russian: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CREATOR_FIXTURE_KEY_SUITE"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", russian ? "(ru)" : "(en)",
                               "-AppleLocale", russian ? "ru_RU" : "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["timeline.keyboard"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func open(_ app: XCUIApplication) {
        let keyboard = app.buttons["timeline.keyboard"]
        if keyboard.value as? String != "Active" { keyboard.tap() }
        XCTAssertEqual(keyboard.value as? String, "Active")
        app.typeKey("r", modifierFlags: .shift)
        XCTAssertTrue(app.buttons["review.category.noPicture"].waitForExistence(timeout: 6))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    @MainActor
    func testSetRangeFromGapAndUseExclusiveBoundary() {
        let app = start()
        open(app)
        let gaps = app.buttons["review.category.noPicture"]
        let shots = app.buttons["review.category.shortShot"]
        let reuse = app.buttons["review.category.repeatedVideo"]
        XCTAssertEqual(gaps.value as? String, "2")
        XCTAssertEqual(shots.value as? String, "1")
        XCTAssertEqual(reuse.value as? String, "2")
        let scope = app.switches["review.scope"]
        XCTAssertFalse(scope.exists)
        capture(app, "Both visual gaps")
        app.buttons["review.mark.noPicture.-1.600"].tap()
        XCTAssertTrue(gaps.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 5))
        open(app)
        XCTAssertTrue(scope.waitForExistence(timeout: 5))
        scope.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(gaps.value as? String, "1")
        XCTAssertEqual(shots.value as? String, "0")
        XCTAssertEqual(reuse.value as? String, "0")
        shots.tap()
        XCTAssertTrue(app.descendants(matching: .any)["review.empty"].waitForExistence(timeout: 4))
        app.buttons["Close"].tap()
        XCTAssertTrue(gaps.waitForNonExistence(timeout: 5))
        let keyboard = app.buttons["timeline.keyboard"]
        if keyboard.value as? String != "Active" { keyboard.tap() }
        app.typeKey("o", modifierFlags: .shift)
        XCTAssertTrue(app.staticTexts["Requested 900"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testCompareTwoUsesThenSelectShortShotWithoutSelectingAGap() {
        let app = start()
        open(app)
        let repeats = app.buttons["review.category.repeatedVideo"]
        repeats.tap()
        let jump = app.buttons["review.jump.repeatedVideo.0.3000.with.0.0"]
        let earlier = app.buttons["review.jump.repeatedVideo.0.0.with.0.3000"]
        XCTAssertTrue(jump.waitForExistence(timeout: 5))
        XCTAssertTrue(earlier.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["review.save"].isEnabled)
        capture(app, "Two uses of the same original")
        jump.tap()
        XCTAssertTrue(repeats.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Selected 3000"].waitForExistence(timeout: 6))
        open(app)
        app.buttons["review.category.shortShot"].tap()
        let shot = app.buttons["review.jump.shortShot.0.900"]
        XCTAssertTrue(shot.waitForExistence(timeout: 5))
        shot.tap()
        XCTAssertTrue(repeats.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Selected 900"].waitForExistence(timeout: 6))
    }

    @MainActor
    func testRussianTouchCommandsAndAccessibleNames() throws {
        let app = start(russian: true)
        app.buttons["timeline.commands"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        search.tap()
        search.typeText("review")
        let command = app.buttons["timeline.perform.review"]
        XCTAssertTrue(command.waitForExistence(timeout: 6))
        XCTAssertEqual(command.label, "Проверка монтажа")
        XCTAssertEqual(app.buttons["timeline.bind.review"].value as? String, "⇧R")
        command.tap()
        let gaps = app.buttons["review.category.noPicture"]
        XCTAssertTrue(gaps.waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons["review.category.repeatedVideo"].label, "Повторы")
        XCTAssertEqual(app.buttons["review.save"].label, "Сохранить отчёт CSV")
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        capture(app, "Проверка монтажа")
        app.buttons["review.jump.noPicture.-1.600"].tap()
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 5))
    }
}
