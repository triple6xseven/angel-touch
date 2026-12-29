// SPDX-License-Identifier: MIT
import CoreGraphics
import XCTest

final class WorkbenchInteractions: XCTestCase {
    @MainActor
    private func start(russian: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--workspace", "-AppleLanguages", russian ? "(ru)" : "(en)",
                               "-AppleLocale", russian ? "ru_RU" : "en_US"]
        app.launchEnvironment["CREATOR_FIXTURE_KEY_SUITE"] = UUID().uuidString
        app.launch()
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(app.buttons["timeline.layout"].waitForExistence(timeout: 20))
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
    private func button(_ app: XCUIApplication, _ id: String,
                        file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let item = app.buttons[id]
        XCTAssertTrue(item.waitForExistence(timeout: 8), "Missing \(id)", file: file, line: line)
        return item
    }

    @MainActor
    private func value(_ element: XCUIElement, _ text: String,
                       file: StaticString = #filePath, line: UInt = #line) {
        let match = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS %@", text), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 7), .completed,
                       "Missing \(text), got \(String(describing: element.value))", file: file, line: line)
    }

    @MainActor
    func testPinAcrossWindowSizesAndToggleWithHardware() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let keyboard = button(app, "timeline.keyboard")
        keyboard.click()
        value(keyboard, "Active")
        app.typeKey("b", modifierFlags: .shift)
        let close = button(app, "timeline.navigator.close")
        let pick = button(app, "timeline.pick.900")
        pick.tap()
        XCTAssertTrue(app.staticTexts["Selected 900"].waitForExistence(timeout: 6))
        XCTAssertTrue(close.exists)
        capture(app, "Pinned list with an exact one-step selection")
        app.buttons["Gaps"].tap()
        button(app, "timeline.gap.0.600").tap()
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 6))
        XCTAssertTrue(close.exists)
        app.buttons["Pending"].tap()
        XCTAssertFalse(app.buttons["timeline.gap.0.600"].isEnabled)
        app.buttons["Pending"].tap()
        app.buttons["desk.small"].tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 6))
        let commands = button(app, "timeline.commands")
        let tools = button(app, "timeline.layout")
        for item in [commands, tools, keyboard] {
            XCTAssertTrue(item.isHittable)
            XCTAssertGreaterThanOrEqual(item.frame.width, 44)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
        }
        XCTAssertFalse(commands.frame.intersects(tools.frame))
        capture(app, "Small window keeps commands and layouts available")
        button(app, "timeline.list").tap()
        XCTAssertTrue(button(app, "timeline.pick.900").isSelected)
        XCTAssertFalse(app.buttons["timeline.pinNavigator"].exists)
        app.buttons["Done"].tap()
        button(app, "desk.large").tap()
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        XCTAssertTrue(button(app, "timeline.pick.900").isSelected)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testClipShortcutsUseOnlyTheVisibleSingleSelection() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let keyboard = button(app, "timeline.keyboard")
        keyboard.click()
        value(keyboard, "Active")
        app.typeKey("b", modifierFlags: .shift)
        let original = button(app, "timeline.pick.0")
        let shortClip = button(app, "timeline.pick.900")
        let selection = button(app, "timeline.selection.open")
        XCTAssertTrue(original.isSelected)
        app.typeKey("v", modifierFlags: [])
        shortClip.click()
        value(selection, "Selected clips 1")
        XCTAssertTrue(shortClip.isSelected)
        XCTAssertFalse(original.isSelected)
        app.typeKey("[", modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Requested 900"].waitForExistence(timeout: 6))
        app.typeKey("]", modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Requested 920"].waitForExistence(timeout: 6))

        original.click()
        value(selection, "Selected clips 2")
        let focusClip = button(app, "timeline.focus")
        XCTAssertFalse(focusClip.isEnabled)
        app.typeKey("[", modifierFlags: [])
        XCTAssertFalse(app.staticTexts["Requested 0"].waitForExistence(timeout: 1))
        XCTAssertTrue(app.staticTexts["Requested 920"].exists)
        app.typeKey("d", modifierFlags: [])
        value(selection, "Selected clips 0")
        XCTAssertTrue(original.isSelected)
        XCTAssertFalse(shortClip.isSelected)
        XCTAssertTrue(focusClip.isEnabled)
        app.typeKey("]", modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Requested 600"].waitForExistence(timeout: 6))
    }

    @MainActor
    func testRightClickOnShortNavigatorClipMarksItsExactRange() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let keyboard = button(app, "timeline.keyboard")
        keyboard.click()
        value(keyboard, "Active")
        app.typeKey("b", modifierFlags: .shift)
        let shortClip = button(app, "timeline.pick.900")
        XCTAssertGreaterThanOrEqual(shortClip.frame.height, 44)
        shortClip.rightClick()
        let mark = button(app, "Mark selected clip")
        capture(app, "Clip commands for a single frame in the pinned list")
        mark.tap()
        value(button(app, "timeline.layout"), "Range marked")
        XCTAssertTrue(button(app, "timeline.pick.0").isSelected)
        XCTAssertFalse(shortClip.isSelected)
        if keyboard.value as? String != "Active" { keyboard.click() }
        value(keyboard, "Active")
        app.typeKey("i", modifierFlags: .shift)
        XCTAssertTrue(app.staticTexts["Requested 900"].waitForExistence(timeout: 6))
        app.typeKey("o", modifierFlags: .shift)
        XCTAssertTrue(app.staticTexts["Requested 920"].waitForExistence(timeout: 6))
    }

    @MainActor
    func testHiddenToolsExposeKeyboardFocusAndSelection() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let keyboard = button(app, "timeline.keyboard")
        keyboard.click()
        value(keyboard, "Active")
        app.typeKey("b", modifierFlags: .shift)
        let shortClip = button(app, "timeline.pick.900")
        app.typeKey("v", modifierFlags: [])
        shortClip.click()
        value(button(app, "timeline.selection.open"), "Selected clips 1")
        app.typeKey("h", modifierFlags: .shift)
        let restore = button(app, "timeline.restoreTools")
        value(restore, "Active")
        value(restore, "Selected clips 1")
        XCTAssertTrue(shortClip.waitForNonExistence(timeout: 6))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        value(restore, "Off")
        app.typeKey("m", modifierFlags: [])
        restore.rightClick()
        button(app, "Keyboard focus").tap()
        value(restore, "Active")
        value(restore, "Selected clips 1")
        capture(app, "Hidden tools with active keyboard and one selected clip")
        app.typeKey("m", modifierFlags: [])
        restore.tap()
        value(keyboard, "Active")
        value(button(app, "timeline.selection.open"), "Markers 1 · Selected clips 1")
        XCTAssertTrue(button(app, "timeline.pick.900").isSelected)
    }

    @MainActor
    func testHideRestoreAndSwitchSetsWithoutLosingMarksOrZoom() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let keyboard = button(app, "timeline.keyboard")
        keyboard.tap()
        value(keyboard, "Active")
        app.typeKey("m", modifierFlags: [])
        let selection = button(app, "timeline.selection.open")
        value(selection, "Markers 1")
        button(app, "timeline.zoomIn").tap()
        value(button(app, "timeline.fit"), "2×")
        let previous = keyboard.frame.minY
        app.typeKey("h", modifierFlags: .shift)
        let restore = button(app, "timeline.restoreTools")
        XCTAssertTrue(app.buttons["timeline.layout"].waitForNonExistence(timeout: 5))
        XCTAssertLessThan(restore.frame.minY, previous - 35)
        XCTAssertTrue(restore.isHittable)
        capture(app, "Focus with an accessible way back")
        restore.tap()
        value(button(app, "timeline.fit"), "2×")
        value(selection, "Markers 1")
        app.typeKey("t", modifierFlags: .shift)
        let tools = button(app, "timeline.layout")
        value(tools, "Markers")
        button(app, "timeline.toggleSnap").tap()
        XCTAssertTrue(app.buttons["timeline.toggleSnap"].isSelected)
        app.typeKey("t", modifierFlags: .shift)
        value(tools, "Audio")
        let sound = button(app, "timeline.library")
        XCTAssertTrue(sound.isHittable)
        sound.tap()
        button(app, "sound.close").tap()
        value(tools, "Audio")
        value(selection, "Markers 1")
    }

    @MainActor
    func testSelectedClipSurvivesMoveUndoAndRedoAtMaximumZoom() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        XCTAssertEqual(app.staticTexts["desk.rounding"].label, "39 / 40")
        let plus = button(app, "timeline.zoomIn")
        for _ in 0..<6 { plus.tap() }
        value(button(app, "timeline.fit"), "64×")
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'timeline.clip.' AND label CONTAINS 'track 0'")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        let persistentID = first.identifier
        let clip = button(app, persistentID)
        let previousLabel = clip.label
        button(app, "desk.move").tap()
        let moved = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label != %@", persistentID, previousLabel)).firstMatch
        XCTAssertTrue(moved.waitForExistence(timeout: 7))
        let movedLabel = moved.label
        app.buttons["desk.undo"].tap()
        XCTAssertTrue(clip.wait(for: \.label, toEqual: previousLabel, timeout: 7))
        app.buttons["desk.redo"].tap()
        XCTAssertTrue(clip.wait(for: \.label, toEqual: movedLabel, timeout: 7))
        value(button(app, "timeline.fit"), "64×")
        capture(app, "Same selected clip revealed after Redo")
    }

    @MainActor
    func testPinOrderAndCancelledLayoutDraft() {
        let app = start()
        defer { XCUIDevice.shared.orientation = .portrait }
        let tools = button(app, "timeline.layout")
        tools.tap()
        button(app, "layout.mode.audio").tap()
        button(app, "layout.cancel").tap()
        value(tools, "Editing")
        tools.tap()
        let edit = app.descendants(matching: .any)["layout.customize"]
        XCTAssertTrue(edit.waitForExistence(timeout: 8))
        edit.tap()
        button(app, "layout.earlier.toggleSnap").tap()
        XCTAssertTrue(button(app, "layout.earlier.toggleSnap").wait(for: \.isEnabled, toEqual: false, timeout: 5))
        button(app, "layout.unpin.markClip").tap()
        XCTAssertFalse(app.buttons["layout.unpin.markClip"].exists)
        capture(app, "Reordered favorite commands")
        app.navigationBars.buttons.firstMatch.tap()
        button(app, "layout.done").tap()
        value(tools, "My tools")
        let snap = button(app, "timeline.toggleSnap")
        let add = button(app, "timeline.addMarker")
        XCTAssertLessThan(snap.frame.midX, add.frame.midX)
        snap.click()
        XCTAssertTrue(snap.isSelected)
        add.click()
        value(button(app, "timeline.selection.open"), "Markers 1")
        capture(app, "Favorite commands ready for mouse input")
    }

    @MainActor
    func testRussianLabelsAndLargeTypeInSmallWindow() {
        let app = start(russian: true)
        defer { XCUIDevice.shared.orientation = .portrait }
        button(app, "desk.small").tap()
        button(app, "desk.text").tap()
        let layout = button(app, "timeline.layout")
        XCTAssertEqual(layout.label, "Вид таймлайна")
        XCTAssertTrue(layout.isHittable)
        layout.tap()
        button(app, "layout.mode.marks").tap()
        button(app, "layout.done").tap()
        value(layout, "Маркеры")
        let marks = button(app, "timeline.selection.open")
        XCTAssertTrue(marks.isHittable)
        XCTAssertFalse(marks.frame.intersects(layout.frame))
        XCTAssertTrue(button(app, "timeline.commands").isHittable)
        capture(app, "Large Russian text and compact actions")
    }
}
