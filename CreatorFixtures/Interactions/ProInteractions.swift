import XCTest

/// Run on an iPad Simulator. Pointer and key event injection require iPadOS.
final class ProInteractions: XCTestCase {
    @MainActor
    private func start() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["timeline.keyboard"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    func testPhysicalKeysAndTimecode() {
        let app = start()
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.click()
        XCTAssertEqual(keyboard.value as? String, "Active")
        app.typeKey("m", modifierFlags: [])
        let flag = app.buttons["timeline.selection.open"]
        XCTAssertEqual(flag.value as? String, "1 markers, 0 clips selected")
        app.typeKey("g", modifierFlags: [])
        let field = app.textFields["timecode.value"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        guard field.exists else { return }
        field.tap()
        field.typeText("0112")
        app.buttons["timecode.go"].tap()
        XCTAssertTrue(app.staticTexts["Requested 840"].waitForExistence(timeout: 6))
        XCTAssertEqual(flag.value as? String, "1 markers, 0 clips selected")
    }

    @MainActor
    func testRemapOnScreenAndRelaunch() {
        let app = start()
        let commands = app.buttons["timeline.commands"]
        commands.tap()
        let binding = app.buttons["timeline.bind.find"]
        XCTAssertTrue(binding.waitForExistence(timeout: 6))
        guard binding.exists else { return }
        XCTAssertEqual(binding.value as? String, "⌘F")
        binding.tap()
        let shift = app.switches["timeline.keyboard.shift"]
        XCTAssertTrue(shift.waitForExistence(timeout: 5))
        shift.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        let save = app.buttons["timeline.keyboard.save"]
        save.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertEqual(binding.value as? String, "⇧⌘F")
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 12))
        commands.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertEqual(binding.value as? String, "⇧⌘F")
        binding.tap()
        let original = app.buttons["Use default for this command"]
        if !original.isHittable { app.swipeUp() }
        original.tap()
        save.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 6))
        XCTAssertEqual(binding.value as? String, "⌘F")
    }

    @MainActor
    func testPointerJogAndContextMenu() {
        let app = start()
        app.buttons["timeline.keyboard"].click()
        app.typeKey("j", modifierFlags: [])
        let jog = app.descendants(matching: .any)["timeline.jog"]
        XCTAssertTrue(jog.waitForExistence(timeout: 6))
        guard jog.exists else { return }
        let point = jog.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        point.scroll(byDeltaX: 48, deltaY: 0)
        let requested = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Requested '")).firstMatch
        XCTAssertTrue(requested.waitForExistence(timeout: 5))
        jog.rightClick()
        let next = app.buttons["Forward five steps"]
        XCTAssertTrue(next.waitForExistence(timeout: 6))
        next.tap()
        XCTAssertTrue(app.staticTexts["Requested 100"].waitForExistence(timeout: 6))
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.lifetime = .keepAlways
        add(proof)
    }
}
