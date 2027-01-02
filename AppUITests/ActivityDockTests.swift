import XCTest

final class ActivityDockTests: XCTestCase {
    func testNativePassivePreviewRecoveryDoesNotBlockWorkspace() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--angel-activity-dock-ui-test", "--angel-held-preview-repair-ui-test",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        func wait(_ message: String, _ predicate: @escaping () -> Bool) -> Bool {
            let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in predicate() }, object: nil)], timeout: 60)
            if result != .completed {
                let hierarchy = XCTAttachment(string: app.debugDescription)
                hierarchy.name = message + " accessibility hierarchy"
                hierarchy.lifetime = .keepAlways; add(hierarchy)
                let screen = XCTAttachment(screenshot:app.screenshot())
                screen.name = message; screen.lifetime = .keepAlways; add(screen)
                XCTFail(message)
            }
            return result == .completed
        }

        let recovery = app.descendants(matching: .any)["preview.recovering"].firstMatch
        let tray = app.buttons["workspace.tasks"]
        let addMedia = app.buttons["workspace.add.persistent"]
        let fullscreen = app.buttons["preview.fullscreen"]
        let undo = app.buttons["workspace.undo"]
        guard wait("Held real preview repair must leave the editor reachable", {
            recovery.exists && addMedia.isHittable && tray.isHittable && tray.isEnabled &&
                fullscreen.isHittable && fullscreen.isEnabled && !undo.isEnabled
        }) else { return }
        let original = addMedia.frame
        tray.tap()
        let toggle = app.buttons["workspace.activity.toggle"]
        guard wait("One tray tap while repair is held must present the actual task panel", {
            toggle.exists && toggle.isHittable && toggle.isEnabled
        }) else { return }
        app.buttons["Done"].tap()
        guard wait("Closing task panel must preserve the pending repair and editor geometry", {
            !toggle.exists && recovery.exists && addMedia.isHittable && addMedia.frame == original &&
                fullscreen.isHittable && !undo.isEnabled
        }) else { return }
        fullscreen.tap()
        let close = app.buttons["preview.fullscreen.close"]
        let cancel = app.buttons["preview.cancelRecovery"].firstMatch
        guard wait("One fullscreen tap while repair is held must present the actual player and Cancel", {
            close.exists && close.isHittable && recovery.exists && cancel.isHittable && cancel.isEnabled
        }) else { return }
        let mounted = XCTAttachment(screenshot:app.screenshot())
        mounted.name = "Fullscreen while passive preview repair is held"
        mounted.lifetime = .keepAlways; add(mounted)
        cancel.tap()
        let retry = app.buttons["preview.retry"].firstMatch
        guard wait("Cancel must drain repair and expose retry without leaving fullscreen", {
            close.isHittable && !recovery.exists && retry.isHittable
        }) else { return }
        close.tap()
        guard wait("Close must restore the same editor without an edit or layout change", {
            !close.exists && addMedia.isHittable && addMedia.frame == original &&
                fullscreen.isHittable && !undo.isEnabled
        }) else { return }
    }

    func testNativeOptionalTaskDockKeepsEditorGeometryAndNotice() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--angel-activity-dock-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { app.terminate() }
        let tray = app.buttons["workspace.tasks"]
        let add = app.buttons["workspace.add.persistent"]
        // The Home tray has the same purpose, but only the mounted
        // editor owns this persistent Add control; wait for it first.
        XCTAssertTrue(add.waitForExistence(timeout: 30), "Activity fixture did not mount the editor.")
        XCTAssertTrue(tray.waitForExistence(timeout: 10))
        let original = add.frame
        XCTAssertFalse(app.buttons["activity.open"].exists)
        tray.tap()
        let toggle = app.buttons["workspace.activity.toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "Off")
        XCTAssertTrue(toggle.isHittable)
        XCTAssertGreaterThanOrEqual(toggle.frame.height, 44)
        // One tap on the visible trailing indicator must activate the
        // full row; do not retry an event that might have been delivered.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
        let enabled = NSPredicate(format: "value == %@", "On")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: toggle)],
                                      timeout: 8), .completed, "One activation must enable the widget.")
        app.buttons["Done"].tap()
        let mini = app.buttons["activity.open"]
        let restore = app.buttons["activity.restore"]
        if restore.waitForExistence(timeout: 2) {
            restore.tap()
        } else {
            XCTAssertTrue(mini.waitForExistence(timeout: 8))
            XCTAssertEqual(add.frame, original)
            mini.tap()
        }
        let hide = app.buttons["activity.hide"]
        XCTAssertTrue(hide.waitForExistence(timeout: 8))
        let dismiss = app.buttons["activity.primary.notice"]
        XCTAssertTrue(dismiss.waitForExistence(timeout: 8))
        hide.tap()
        XCTAssertTrue(restore.waitForExistence(timeout: 8))
        XCTAssertEqual(add.frame, original)
        // Hiding a window cannot consume an unread update.
        restore.tap()
        XCTAssertTrue(dismiss.waitForExistence(timeout: 8))
        dismiss.tap()
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: restore)], timeout: 8), .completed)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: mini)], timeout: 8), .completed)
        XCTAssertEqual(add.frame, original)
        XCTAssertTrue(add.isHittable)
        tray.tap()
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        XCTAssertEqual(toggle.value as? String, "On")
        // The text side is the same target, not a second control.
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.5)).tap()
        let disabled = NSPredicate(format: "value == %@", "Off")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: disabled, object: toggle)],
                                      timeout: 8), .completed, "One activation must disable the widget.")
        app.buttons["Done"].tap()
        XCTAssertFalse(mini.exists)
    }
}
