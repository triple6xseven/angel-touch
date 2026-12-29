import XCTest

/// Run on an iPad Simulator. Pointer and key event injection require iPadOS.
final class ProInteractions: XCTestCase {
    @MainActor
    private func start(_ flags: [String] = [], language: String = "en") -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["CREATOR_FIXTURE_KEY_SUITE"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "ru" ? "ru_RU" : "en_US"] + flags
        app.launch()
        let entry = flags.contains("--jog") ? "jog.clear" : "timeline.keyboard"
        XCTAssertTrue(app.buttons[entry].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func assertValue(_ element: XCUIElement, _ expected: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [state], timeout: 6), .completed,
                       "Expected \(expected), got \(String(describing: element.value))", file: file, line: line)
    }

    @MainActor
    func testDenseFitTapAndZoom() {
        let app = start(["--dense"])
        let ruler = app.descendants(matching: .any)["timeline.ruler"]
        XCTAssertTrue(ruler.waitForExistence(timeout: 8))
        let point = ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5))
        point.withOffset(CGVector(dx: 0, dy: 48)).tap()
        let hit = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Selected '")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 6))
        app.buttons["timeline.focus"].tap()
        XCTAssertEqual(app.buttons["timeline.fit"].value as? String, "64×")
        app.buttons["timeline.fit"].tap()
        XCTAssertEqual(app.buttons["timeline.fit"].value as? String, "1×")
    }

    @MainActor
    func testArrowRepeatsAreBufferedWhileASeekIsPending() {
        let app = start(["--pending"])
        app.buttons["timeline.keyboard"].tap()
        for _ in 0..<3 { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        XCTAssertTrue(app.staticTexts["Mounted"].exists)
        app.buttons["Pending"].tap()
        XCTAssertTrue(app.staticTexts["Requested 60"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testEscapeDiscardsBufferedArrowRepeats() {
        let app = start(["--pending"])
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.tap()
        assertValue(keyboard, "Active")
        for _ in 0..<3 { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        assertValue(keyboard, "Off")
        keyboard.tap()
        assertValue(keyboard, "Active")
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: [])
        app.buttons["Pending"].tap()
        // Only the single step entered after refocusing may reach the player.
        XCTAssertTrue(app.staticTexts["Requested 20"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testEscapeInTimecodeFieldPreservesTimelineFocus() {
        let app = start()
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.tap()
        assertValue(keyboard, "Active")
        app.typeKey("g", modifierFlags: [])
        let field = app.textFields["timecode.value"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("0112")
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        // iPadOS may dismiss just the software keyboard or cancel the sheet.
        if !field.waitForNonExistence(timeout: 2) {
            app.buttons["Cancel"].tap()
            XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        }
        assertValue(keyboard, "Active")
        app.typeKey("m", modifierFlags: [])
        assertValue(app.buttons["timeline.selection.open"], "Markers 1 · Selected clips 0")
    }

    @MainActor
    func testPhysicalKeysAndTimecode() {
        let app = start()
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.click()
        assertValue(keyboard, "Active")
        app.typeKey("m", modifierFlags: [])
        let flag = app.buttons["timeline.selection.open"]
        assertValue(flag, "Markers 1 · Selected clips 0")
        app.typeKey("g", modifierFlags: [])
        let field = app.textFields["timecode.value"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        guard field.exists else { return }
        field.tap()
        field.typeText("0112")
        app.buttons["timecode.go"].tap()
        XCTAssertTrue(app.staticTexts["Requested 840"].waitForExistence(timeout: 6))
        XCTAssertEqual(flag.value as? String, "Markers 1 · Selected clips 0")
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        app.typeKey("j", modifierFlags: [])
        XCTAssertTrue(app.descendants(matching: .any)["timeline.jog"].waitForExistence(timeout: 5))
        app.typeKey(XCUIKeyboardKey.escape, modifierFlags: [])
        assertValue(keyboard, "Off")
        app.typeKey("m", modifierFlags: [])
        XCTAssertEqual(flag.value as? String, "Markers 1 · Selected clips 0")
        keyboard.click()
        assertValue(keyboard, "Active")
        app.typeKey("m", modifierFlags: [])
        assertValue(flag, "Markers 2 · Selected clips 0")
    }

    @MainActor
    func testRecordConflictUnassignmentAndRestore() {
        let app = start()
        app.buttons["timeline.commands"].tap()
        let binding = app.buttons["timeline.bind.clipList"]
        let other = app.buttons["timeline.bind.timecode"]
        XCTAssertTrue(binding.waitForExistence(timeout: 6))
        XCTAssertEqual(binding.value as? String, "B")
        binding.tap()
        let record = app.buttons["timeline.keyboard.record"]
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        record.tap()
        app.typeKey("g", modifierFlags: [])
        let chord = app.descendants(matching: .any)["timeline.keyboard.chord"]
        XCTAssertTrue(chord.wait(for: \.label, toEqual: "G", timeout: 5))
        let save = app.buttons["timeline.keyboard.save"]
        save.tap()
        let accept = app.buttons["Reassign shortcut"]
        XCTAssertTrue(accept.waitForExistence(timeout: 4))
        accept.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertEqual(binding.value as? String, "G")
        XCTAssertEqual(other.value as? String, "Unassigned")
        let reset = app.buttons["Use default for this command"]
        for (index, item) in [binding, other].enumerated() {
            item.tap()
            XCTAssertTrue(save.waitForExistence(timeout: 5))
            if index == 1 { XCTAssertFalse(save.isEnabled) }
            if !reset.isHittable { app.swipeUp() }
            reset.tap()
            save.tap()
            XCTAssertTrue(binding.waitForExistence(timeout: 6))
        }
        XCTAssertEqual(binding.value as? String, "B")
        XCTAssertEqual(other.value as? String, "G")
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
        app.buttons["Done"].tap()
        XCTAssertTrue(binding.waitForNonExistence(timeout: 5))
        let keyboard = app.buttons["timeline.keyboard"]
        keyboard.tap()
        assertValue(keyboard, "Active")
        let find = app.buttons["timeline.find.all"]
        app.typeKey("f", modifierFlags: .command)
        XCTAssertFalse(find.waitForExistence(timeout: 1), "The old binding still opened Find")
        app.typeKey("f", modifierFlags: [.shift, .command])
        XCTAssertTrue(find.waitForExistence(timeout: 6))
        app.buttons["Close"].tap()
        XCTAssertTrue(find.waitForNonExistence(timeout: 5))
        commands.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        binding.tap()
        let original = app.buttons["Use default for this command"]
        if !original.isHittable { app.swipeUp() }
        original.tap()
        save.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 6))
        XCTAssertEqual(binding.value as? String, "⌘F")
    }

    @MainActor
    func testUnreadableKeyFileRequiresExplicitBackupBeforeReassignment() {
        let app = start(["--damaged-keys"])
        app.launchArguments.removeAll { $0 == "--damaged-keys" }
        let commands = app.buttons["timeline.commands"]
        let recover = app.buttons["timeline.keyboard.recover"]
        let binding = app.buttons["timeline.bind.find"]
        commands.tap()
        XCTAssertTrue(recover.waitForExistence(timeout: 6))
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertFalse(binding.isEnabled)
        recover.tap()
        app.buttons["Cancel"].tap()
        XCTAssertTrue(recover.waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 10))
        commands.tap()
        XCTAssertTrue(recover.waitForExistence(timeout: 6))
        recover.tap()
        app.buttons["Back up and reset"].tap()
        XCTAssertTrue(recover.waitForNonExistence(timeout: 5))
        XCTAssertTrue(binding.isEnabled)
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 10))
        commands.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 6))
        XCTAssertFalse(recover.exists)
        XCTAssertTrue(binding.isEnabled)
    }

    @MainActor
    func testRussianTimelineAndProfilesPersistWithoutMutatingActiveKeys() {
        let app = start(language: "ru")
        let commands = app.buttons["timeline.commands"]
        commands.tap()
        let profiles = app.descendants(matching: .any)["timeline.profiles.open"]
        XCTAssertTrue(profiles.waitForExistence(timeout: 5))
        profiles.tap()
        let name = app.textFields["timeline.profiles.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Montage")
        let save = app.buttons["timeline.profiles.save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 10))
        commands.tap()
        profiles.tap()
        let saved = app.buttons["timeline.profiles.saved.Montage"]
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["timeline.profiles.actions.Montage"].waitForExistence(timeout: 5))
        saved.tap()
        XCTAssertTrue(app.staticTexts["Совпадает с текущей раскладкой."].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["timeline.profiles.apply"].isEnabled)
    }

    @MainActor
    func testProfilePreviewApplyRelaunchAndRestore() {
        let app = start(["--seed-profile"])
        app.launchArguments.removeAll { $0 == "--seed-profile" }
        let commands = app.buttons["timeline.commands"]
        let profiles = app.descendants(matching: .any)["timeline.profiles.open"]
        commands.tap()
        profiles.tap()
        let alternate = app.buttons["timeline.profiles.saved.Offline"]
        XCTAssertTrue(alternate.waitForExistence(timeout: 5))
        alternate.tap()
        let apply = app.buttons["timeline.profiles.apply"]
        XCTAssertTrue(app.staticTexts["⌘F → Unassigned"].waitForExistence(timeout: 5))
        app.buttons["Close"].tap()
        XCTAssertTrue(apply.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["timeline.profiles.previous"].exists)
        alternate.tap()
        apply.tap()
        XCTAssertTrue(app.buttons["timeline.profiles.previous"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 10))
        commands.tap()
        let binding = app.buttons["timeline.bind.find"]
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertEqual(binding.value as? String, "Unassigned")
        profiles.tap()
        app.buttons["timeline.profiles.previous"].tap()
        XCTAssertTrue(app.staticTexts["Unassigned → ⌘F"].waitForExistence(timeout: 5))
        apply.tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(commands.waitForExistence(timeout: 10))
        commands.tap()
        XCTAssertTrue(binding.waitForExistence(timeout: 5))
        XCTAssertEqual(binding.value as? String, "⌘F")
    }

    @MainActor
    func testOpposingScrollEventsMoveInOppositeDirectionsOnGrid() throws {
        let app = start(["--jog"])
        let jog = app.descendants(matching: .any)["timeline.jog"]
        XCTAssertTrue(jog.waitForExistence(timeout: 6))
        let point = jog.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let response = app.staticTexts["jog.response"]
        let moved = NSPredicate(format: "label BEGINSWITH 'Requested '")
        let reset = app.buttons["jog.clear"]
        var movements: [Int] = []
        for delta in [-200.0, 200.0] {
            point.hover()
            point.scroll(byDeltaX: CGFloat(delta), deltaY: 0)
            XCTAssertTrue(response.waitForExistence(timeout: 5))
            let changed = XCTNSPredicateExpectation(predicate: moved, object: response)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 6), .completed, response.label)
            let target = try XCTUnwrap(Int(response.label.dropFirst("Requested ".count)))
            XCTAssertTrue((0...6_000).contains(target))
            XCTAssertTrue(target.isMultiple(of: 20))
            XCTAssertNotEqual(target, 3_000)
            movements.append(target - 3_000)
            reset.tap()
            XCTAssertTrue(response.wait(for: \.label, toEqual: "Idle", timeout: 5))
        }
        XCTAssertLessThan(movements[0] * movements[1], 0)
    }

    @MainActor
    func testJogContextMenuFromTheTimeline() {
        let app = start()
        app.buttons["timeline.keyboard"].click()
        app.typeKey("j", modifierFlags: [])
        let jog = app.descendants(matching: .any)["timeline.jog"]
        XCTAssertTrue(jog.waitForExistence(timeout: 6))
        guard jog.exists else { return }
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
