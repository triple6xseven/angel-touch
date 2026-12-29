import XCTest

final class TimelineInteractions: XCTestCase {
    @MainActor
    func testCompactNavigation() {
        let app = XCUIApplication()
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let plus = app.buttons["timeline.zoomIn"]
        XCTAssertTrue(plus.waitForExistence(timeout: 12))
        guard plus.exists else { return }
        XCTAssertGreaterThanOrEqual(plus.frame.height, 44)
        XCTAssertGreaterThanOrEqual(plus.frame.width, 44)
        plus.tap()
        let fit = app.buttons["timeline.fit"]
        XCTAssertEqual(fit.value as? String, "2×")
        app.buttons["timeline.focus"].tap()
        XCTAssertEqual(fit.value as? String, "10×")
        fit.tap()
        XCTAssertEqual(fit.value as? String, "1×")
        app.buttons["timeline.forward"].tap()
        XCTAssertTrue(app.staticTexts["Requested 20"].waitForExistence(timeout: 3))
        app.buttons["timeline.next"].tap()
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 3))
        app.buttons["Pending"].tap()
        XCTAssertFalse(app.buttons["timeline.next"].isEnabled)
        app.buttons["Pending"].tap()
        app.buttons["timeline.list"].tap()
        let narrow = app.buttons["timeline.pick.900"]
        XCTAssertTrue(narrow.waitForExistence(timeout: 4))
        narrow.tap()
        XCTAssertTrue(app.staticTexts["Selected 900"].waitForExistence(timeout: 4))
        app.buttons["timeline.end"].tap()
        XCTAssertTrue(app.staticTexts["Requested 920"].waitForExistence(timeout: 4))
        app.buttons["timeline.list"].tap()
        let gaps = app.buttons["Gaps"]
        XCTAssertTrue(gaps.waitForExistence(timeout: 3))
        gaps.tap()
        let gap = app.buttons["timeline.gap.0.600"]
        XCTAssertTrue(gap.waitForExistence(timeout: 3))
        gap.tap()
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 4))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        add(shot)
    }
}
