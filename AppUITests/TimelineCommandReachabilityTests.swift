import XCTest

/// Exercise the shipping phone workspace's real command palette and keypad.
/// This is not a hardware Bluetooth or keyboard event-injection witness.
final class TimelineCommandReachabilityTests: XCTestCase {
    private func wait(_ message: String, app: XCUIApplication, timeout: TimeInterval = 30,
                      _ predicate: @escaping () -> Bool) -> Bool {
        let condition = NSPredicate { _, _ in predicate() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: nil)], timeout: timeout)
        if result != .completed {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = message + " · accessibility"; tree.lifetime = .keepAlways; add(tree)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = message; shot.lifetime = .keepAlways; add(shot)
        }
        XCTAssertEqual(result, .completed, message)
        return result == .completed
    }

    private func reveal(_ element: XCUIElement, app: XCUIApplication) -> Bool {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
        }
        return element.exists && element.isHittable
    }

    private func openTimecode(_ app: XCUIApplication) -> Bool {
        let commands = app.buttons["timeline.commands"]
        guard reveal(commands, app: app) else { XCTFail("Commands not reachable"); return false }
        commands.tap()
        let search = app.searchFields.firstMatch
        guard wait("Search in actual command palette not reachable", app: app,
                   { search.exists && search.isHittable }) else { return false }
        search.tap()
        search.typeText("Go to timecode")
        let command = app.buttons["timeline.perform.timecode"]
        guard wait("Timecode command not reachable after typing with timeline focus", app: app,
                   { command.exists && command.isHittable && command.isEnabled }) else { return false }
        command.tap()
        let entry = app.textFields["timecode.value"]
        return wait("Command palette did not open timecode editor", app: app,
                    { entry.exists && entry.isHittable })
    }

    func testNativeCommandPaletteTimecodeRecovery() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--angel-gesture-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let full = app.buttons["preview.fullscreen"]
        guard wait("Shipping video fixture did not mount", app: app, timeout: 100,
                   { full.exists && full.value as? String == "gesture-fixture" }) else { return }
        let focus = app.buttons["timeline.keyboard"]
        let ruler = app.descendants(matching: .any)["timeline.ruler"]
        let undo = app.buttons["workspace.undo"]
        guard reveal(focus, app: app) else { XCTFail("Timeline focus not reachable"); return }
        guard wait("Initial timeline not settled", app: app,
                   { focus.isHittable && ruler.exists && ruler.value is String && ruler.value as? String != "Seeking" }) else { return }
        guard let initial = ruler.value as? String else { XCTFail("Missing initial composition time"); return }
        focus.tap()
        guard wait("Keyboard focus did not activate", app: app, { focus.value as? String == "Active" }),
              openTimecode(app) else { return }
        let entry = app.textFields["timecode.value"]
        let go = app.buttons["timecode.go"]
        let cancel = app.buttons["Cancel"]
        entry.tap()
        entry.typeText("99")
        guard wait("Invalid timecode must stay editable with Cancel reachable", app: app,
                   { entry.value as? String == "99" && go.exists && !go.isEnabled && cancel.isHittable }) else { return }
        cancel.tap()
        guard wait("Cancellation changed the clock or stranded timeline focus", app: app,
                   { !entry.exists && focus.exists && focus.value as? String == "Active" &&
                     ruler.value as? String == initial }) else { return }

        guard openTimecode(app) else { return }
        entry.tap()
        entry.typeText("0112")
        guard wait("Valid input must enable Go without hiding the keyboard", app: app,
                   { entry.value as? String == "0112" && go.isEnabled && go.isHittable }) else { return }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Timecode keypad and reachable Go"; shot.lifetime = .keepAlways; add(shot)
        go.tap()
        guard wait("Real seek did not settle or editor did not recover", app: app,
                   { !entry.exists && focus.exists && focus.value as? String == "Active" &&
                     ruler.value as? String == "00:00:01:12" }) else { return }
        XCTAssertTrue(undo.exists, "Undo control disappeared")
        XCTAssertFalse(undo.isEnabled, "Navigation created an edit history entry")
        focus.tap()
        guard wait("Timeline focus cannot be released by touch", app: app,
                   { focus.value as? String == "Off" }) else { return }
        guard openTimecode(app) else { return }
        cancel.tap()
        guard wait("Commands are not available with focus off", app: app,
                   { !entry.exists && focus.value as? String == "Off" }) else { return }
    }
}
