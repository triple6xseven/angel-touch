import XCTest

final class SelectionInteractions: XCTestCase {
    @MainActor
    private func reveal(_ control: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !control.isHittable { app.swipeUp() }
        XCTAssertTrue(control.isHittable)
    }

    @MainActor
    func testSessionRangeAndNote() {
        let app = XCUIApplication()
        app.launch()
        let panel = app.buttons["timeline.selection.open"]
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        panel.tap()
        let clip = app.buttons["timeline.range.clip"]
        XCTAssertTrue(clip.waitForExistence(timeout: 4))
        clip.tap()
        XCTAssertTrue(app.buttons["Clear range"].waitForExistence(timeout: 4))
        let add = app.buttons["timeline.marker.add"]
        reveal(add, in: app)
        add.tap()
        let save = app.buttons["timeline.marker.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 4))
        save.tap()
        let pick = app.buttons["Select clips touching range"]
        reveal(pick, in: app)
        pick.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 4))
        XCTAssertEqual(panel.value as? String, "Markers 1 · Selected clips 1")
        XCTAssertTrue(app.buttons["Finish selecting clips"].exists)
        app.buttons["Finish selecting clips"].tap()
        XCTAssertEqual(panel.value as? String, "Markers 1 · Selected clips 0")
    }

    @MainActor
    func testFixtureDuplicateThenUndoRedo() {
        let app = XCUIApplication()
        app.launchArguments = ["--batch"]
        app.launch()
        let bookmark = app.staticTexts["fixture.batch.bookmark"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 10))
        XCTAssertEqual(bookmark.label, "Playhead 120 · 0 selected")
        let first = app.buttons["Clip at 60"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        app.buttons["Clip at 720"].tap()
        app.buttons["timeline.selection.open"].tap()
        XCTAssertTrue(app.navigationBars["Timeline tools"].waitForExistence(timeout: 5))
        let duplicate = app.buttons["timeline.batch.duplicate"]
        reveal(duplicate, in: app)
        duplicate.tap()
        XCTAssertTrue(app.staticTexts["Count 4"].waitForExistence(timeout: 4))
        XCTAssertTrue(bookmark.wait(for: \.label, toEqual: "Playhead 1080 · 2 selected", timeout: 5), bookmark.label)
        app.buttons["Undo"].tap()
        XCTAssertTrue(app.staticTexts["Count 2"].exists)
        XCTAssertTrue(bookmark.wait(for: \.label, toEqual: "Playhead 120 · 2 selected", timeout: 5), bookmark.label)
        app.buttons["Redo"].tap()
        XCTAssertTrue(app.staticTexts["Count 4"].exists)
        XCTAssertTrue(bookmark.wait(for: \.label, toEqual: "Playhead 1080 · 2 selected", timeout: 5), bookmark.label)
    }
}
