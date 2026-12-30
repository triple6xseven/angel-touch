// SPDX-License-Identifier: MIT
import CoreGraphics
import XCTest

final class ActivityInteractions: XCTestCase {
    @MainActor
    private func start(_ flags: String..., russian: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = flags + ["-AppleLanguages", russian ? "(ru)" : "(en)",
                                       "-AppleLocale", russian ? "ru_RU" : "en_US"]
        app.launch()
        return app
    }

    @MainActor
    @discardableResult
    private func button(_ app: XCUIApplication, _ key: String, timeout: TimeInterval = 7) -> XCUIElement {
        let control = app.buttons[key]
        XCTAssertTrue(control.waitForExistence(timeout: timeout), "Expected " + key)
        return control
    }

    @MainActor
    private func showMini(_ app: XCUIApplication) {
        let open = app.buttons["activity.open"]
        let tab = app.buttons["activity.restore"]
        let either = app.buttons.matching(NSPredicate(format: "identifier IN %@", ["activity.open", "activity.restore"]))
        XCTAssertTrue(either.firstMatch.waitForExistence(timeout: 22))
        if tab.exists {
            tab.tap()
            button(app, "activity.minimize").tap()
        }
        XCTAssertTrue(open.waitForExistence(timeout: 6))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ title: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = title
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func state(_ app: XCUIApplication, _ expected: String) {
        XCTAssertTrue(app.staticTexts["probe.result"].wait(for: \.label, toEqual: expected, timeout: 5))
    }

    @MainActor
    private func waitForValue(_ app: XCUIApplication, _ key: String, _ value: String, exact: Bool = false,
                              file: StaticString = #filePath, line: UInt = #line) {
        // SwiftUI can publish a new AX value after the button is already
        // present. Resolve the matching snapshot instead of reading stale UI.
        let format = exact ? "identifier == %@ AND value == %@" : "identifier == %@ AND value CONTAINS %@"
        let matches = app.buttons.matching(NSPredicate(format: format, key, value))
        XCTAssertTrue(matches.firstMatch.waitForExistence(timeout: 6),
                      "Expected \(key) to report \(value)", file: file, line: line)
    }

    @MainActor
    func testRealHomeProjectsAndCropRoutes() {
        let app = start("--activity-live")
        showMini(app)
        let projects = button(app, "Projects")
        let top = projects.frame.minY
        capture(app, "Angel Touch home with live task owners")
        button(app, "activity.hide").tap()
        let tab = button(app, "activity.restore")
        XCTAssertEqual(projects.frame.minY, top, accuracy: 1)
        projects.tap()
        let home = button(app, "Home")
        XCTAssertTrue(tab.exists)
        capture(app, "Projects with the widget tucked away")
        home.tap()
        XCTAssertTrue(projects.waitForExistence(timeout: 6))
        tab.tap()
        let crop = button(app, "activity.primary.crops")
        capture(app, "Live crop and workspace notice")
        crop.tap()
        XCTAssertTrue(app.navigationBars["Fast crop"].waitForExistence(timeout: 8))
        button(app, "Done").tap()
        XCTAssertTrue(app.navigationBars["Fast crop"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(button(app, "activity.open").isEnabled)
    }

    @MainActor
    func testHidingKeepsWorkAndTheWindowInteractive() {
        let app = start()
        showMini(app)
        let open = app.buttons["activity.open"]
        let edit = button(app, "probe.edit")
        let before = edit.frame
        waitForValue(app, "activity.open", "2 of 8")
        button(app, "activity.next").tap()
        waitForValue(app, "activity.open", "Workspace update")
        button(app, "activity.next").tap()
        button(app, "probe.Work").tap()
        waitForValue(app, "activity.open", "3 of 8")
        open.tap()
        let minimize = button(app, "activity.minimize")
        XCTAssertGreaterThanOrEqual(minimize.frame.height, 44)
        edit.tap()
        state(app, "Clicks 1 · Cancels 0 · Tasks 2 · Changes 0")
        button(app, "activity.hide").tap()
        let restore = button(app, "activity.restore")
        XCTAssertGreaterThanOrEqual(restore.frame.width, 44)
        XCTAssertEqual(edit.frame, before)
        edit.tap()
        state(app, "Clicks 2 · Cancels 0 · Tasks 2 · Changes 0")
        app.typeKey("u", modifierFlags: [.command, .shift])
        XCTAssertTrue(minimize.waitForExistence(timeout: 6))
        button(app, "activity.pin.notice").tap()
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        waitForValue(app, "activity.open", "Workspace update")
        capture(app, "Pinned result preserves the running scan")
        open.tap()
        button(app, "activity.primary.notice").tap()
        state(app, "Clicks 2 · Cancels 0 · Tasks 1 · Changes 0")
        XCTAssertTrue(open.waitForExistence(timeout: 6))
        open.tap()
        button(app, "activity.primary.scan").tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 6))
        alert.buttons["Keep task"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 6))
        state(app, "Clicks 2 · Cancels 0 · Tasks 1 · Changes 0")
        button(app, "activity.primary.scan").tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 6))
        alert.buttons["Cancel scan"].tap()
        state(app, "Clicks 2 · Cancels 1 · Tasks 0 · Changes 0")
        XCTAssertTrue(minimize.waitForNonExistence(timeout: 5))
        XCTAssertFalse(restore.exists)
        XCTAssertFalse(open.exists)
    }

    @MainActor
    func testMovingResizingBlockingAndSwitchingProject() {
        let app = start("--pink")
        showMini(app)
        let mini = button(app, "activity.open")
        mini.click()
        let move = button(app, "activity.move")
        move.click()
        let left = app.buttons["activity.position.bottomLeft"]
        if left.waitForExistence(timeout: 2) { left.click() }
        else { button(app, "Bottom left").click() }
        waitForValue(app, "activity.move", "Bottom left", exact: true)
        XCTAssertEqual(move.label, "Move widget")
        button(app, "activity.minimize").tap()
        XCTAssertTrue(mini.waitForExistence(timeout: 4))
        let stage = app.descendants(matching: .any)["probe.stage"]
        XCTAssertTrue(stage.waitForExistence(timeout: 5))
        let from = mini.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let to = stage.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.06))
        from.press(forDuration: 0.12, thenDragTo: to)
        if mini.exists { mini.tap() }
        waitForValue(app, "activity.move", "Top right", exact: true)
        button(app, "probe.Phone").tap()
        let minimize = button(app, "activity.minimize")
        XCTAssertTrue(minimize.isHittable)
        capture(app, "320 pt panel with active work")
        button(app, "probe.Small").tap()
        XCTAssertTrue(minimize.isHittable)
        minimize.tap()
        XCTAssertTrue(mini.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(mini.frame.width, 52)
        XCTAssertGreaterThanOrEqual(mini.frame.width, 44)
        capture(app, "206 pt compact window")
        button(app, "probe.Wide").tap()
        XCTAssertGreaterThan(mini.frame.width, 100)
        button(app, "probe.Block").tap()
        XCTAssertTrue(mini.waitForNonExistence(timeout: 6))
        button(app, "probe.Block").tap()
        XCTAssertTrue(mini.waitForExistence(timeout: 6))
        mini.tap()
        XCTAssertTrue(minimize.waitForExistence(timeout: 6))
        button(app, "probe.Replace").tap()
        XCTAssertTrue(minimize.waitForNonExistence(timeout: 6))
        state(app, "Clicks 0 · Cancels 0 · Tasks 2 · Changes 1")
    }

    @MainActor
    func testLargeRussianLabelsAndFocus() throws {
        let app = start("--activity-large", russian: true)
        showMini(app)
        let open = button(app, "activity.open")
        XCTAssertEqual(open.label, "Все задачи")
        XCTAssertGreaterThanOrEqual(open.frame.height, 44)
        open.tap()
        let hide = button(app, "activity.hide")
        XCTAssertEqual(hide.label, "Скрыть виджет")
        XCTAssertTrue(hide.isHittable)
        capture(app, "Large Russian task controls")
        hide.tap()
        let restore = button(app, "activity.restore")
        XCTAssertEqual(restore.label, "Показать виджет")
        restore.tap()
        button(app, "activity.minimize").tap()
        XCTAssertTrue(open.waitForExistence(timeout: 6))
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
    }
}
