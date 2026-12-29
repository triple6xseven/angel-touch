// SPDX-License-Identifier: MIT
import Foundation
import XCTest

final class AudioInteractions: XCTestCase {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    @MainActor
    private func start() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--audio", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        guard app.buttons["fixture.audio.mount"].waitForExistence(timeout: 20) else {
            throw Failure(detail: "AudioFixture was not mounted. Check --audio and the Debug configuration.")
        }
        return app
    }

    @MainActor
    private func trace(_ text: String) {
        print("[AudioInteractions] \(text)")
        let log = XCTAttachment(string: text)
        log.name = "Audio fixture"
        log.lifetime = .keepAlways
        add(log)
    }

    @MainActor
    private func screenshot(_ name: String, in app: XCUIApplication) {
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = name
        proof.lifetime = .keepAlways
        add(proof)
    }

    /// The debug host publishes its actual result or error in the accessibility
    /// tree. An error is terminal, so a failed decoder never becomes a timeout.
    @MainActor
    private func result(_ id: String, in app: XCUIApplication, timeout: TimeInterval = 20) throws -> String {
        let predicate = NSPredicate(format: "identifier == %@ OR identifier == %@", id, "fixture.audio.failure")
        let marker = app.staticTexts.matching(predicate).firstMatch
        guard marker.waitForExistence(timeout: timeout) else {
            screenshot("Missing \(id)", in: app)
            trace("Timeout waiting for \(id)")
            throw Failure(detail: "No result for \(id).")
        }
        let error = app.staticTexts["fixture.audio.failure"]
        if error.exists {
            let text = error.label
            trace(text)
            screenshot("Audio fixture failure", in: app)
            throw Failure(detail: text)
        }
        let text = marker.label
        trace(text)
        return text
    }

    @MainActor
    private func mount(_ app: XCUIApplication) throws {
        app.buttons["fixture.audio.mount"].tap()
        let signal = try result("fixture.audio.waveform", in: app)
        XCTAssertEqual(signal, "Timeline read 150 bins · pulse and silence")
    }

    @MainActor
    private func cleanup(_ app: XCUIApplication) {
        let cancel = app.buttons["audio.mix.cancel"]
        if cancel.exists, cancel.isHittable { cancel.tap() }
        let remove = app.buttons["fixture.audio.cleanup"]
        guard remove.waitForExistence(timeout: 5), remove.isHittable else {
            let error = app.staticTexts["fixture.audio.failure"]
            if error.exists { trace(error.label) }
            XCTFail("No control to discard the diagnostic import.")
            return
        }
        remove.tap()
        guard app.staticTexts["fixture.audio.cleaned"].waitForExistence(timeout: 5) else {
            let error = app.staticTexts["fixture.audio.failure"]
            if error.exists { trace(error.label) }
            XCTFail("Diagnostic import removal was not confirmed.")
            return
        }
    }

    @MainActor
    private func openMix(_ app: XCUIApplication, inherited: Bool = false) throws {
        app.buttons[inherited ? "fixture.audio.inherited" : "fixture.audio.mix"].tap()
        let apply = app.buttons["audio.mix.apply"]
        guard apply.waitForExistence(timeout: 6) else { throw Failure(detail: "Missing Apply button.") }
        XCTAssertFalse(apply.isEnabled)
        XCTAssertTrue(app.descendants(matching: .any)["audio.mix.waveform"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testNativePCMAndCache() throws {
        let app = try start()
        app.buttons["fixture.audio.smoke"].tap()
        let message = try result("fixture.audio.smokeResult", in: app, timeout: 100)
        XCTAssertTrue(message.contains("240 PCM bins"), message)
        XCTAssertTrue(message.contains("delayed video"), message)
        XCTAssertTrue(message.contains("cache verified"), message)
    }

    @MainActor
    func testMountedTimelineWaveformVisibility() throws {
        let app = try start()
        defer { cleanup(app) }
        try mount(app)
        screenshot("Measured source waveform", in: app)
        let toggle = app.buttons["timeline.waveforms"]
        let commands = app.buttons["timeline.commands"]
        guard commands.waitForExistence(timeout: 5) else { throw Failure(detail: "Missing timeline toolbar.") }
        // Anchor to the application before the leading button scrolls offscreen.
        // Stop each drag before releasing to avoid coasting past the button.
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
        let y = commands.frame.midY - app.frame.minY
        let start = top.withOffset(CGVector(dx: 102, dy: y))
        let end = top.withOffset(CGVector(dx: -102, dy: y))
        for _ in 0..<7 {
            if toggle.exists && toggle.isHittable { break }
            start.press(forDuration: 0.10, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
        }
        guard toggle.exists, toggle.isHittable else { throw Failure(detail: "The waveform button was not reachable.") }
        XCTAssertEqual(toggle.value as? String, "On")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "Off")
        screenshot("Waveform hidden", in: app)
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "On")
        XCTAssertEqual(try result("fixture.audio.report", in: app), "No commits")
    }

    @MainActor
    func testFadeHandlesCancelThenApplySingleTick() throws {
        let app = try start()
        defer { cleanup(app) }
        try mount(app)
        try openMix(app)
        let interval = app.staticTexts["audio.mix.interval"]
        guard interval.waitForExistence(timeout: 5) else { throw Failure(detail: "Missing mix interval.") }
        let initial = interval.label
        for side in ["fadeIn", "fadeOut"] {
            let handle = app.descendants(matching: .any)["audio.mix.\(side).handle"]
            guard handle.isHittable else { throw Failure(detail: "Missing draggable \(side) handle.") }
            let prior = interval.label
            let center = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let target = center.withOffset(CGVector(dx: side == "fadeIn" ? 60 : -60, dy: 0))
            center.press(forDuration: 0.15, thenDragTo: target, withVelocity: .slow, thenHoldForDuration: 0.2)
            XCTAssertNotEqual(interval.label, prior, "Dragging \(side) must change the timeline interval.")
        }
        XCTAssertTrue(app.buttons["audio.mix.apply"].isEnabled)
        screenshot("Draft fades over waveform", in: app)
        app.buttons["audio.mix.cancel"].tap()
        XCTAssertEqual(try result("fixture.audio.report", in: app), "No commits")

        try openMix(app)
        XCTAssertEqual(interval.label, initial)
        app.buttons["audio.mix.mute"].tap()
        XCTAssertTrue(app.staticTexts["audio.mix.level"].label.contains("−∞"))
        let fine = app.switches["audio.mix.precision"]
        let addTick = app.buttons["audio.mix.fadeIn.plus"]
        for _ in 0..<4 {
            if addTick.exists && addTick.isHittable { break }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.75))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.46))
            start.press(forDuration: 0.10, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        guard fine.exists, fine.isHittable, addTick.exists, addTick.isHittable else {
            throw Failure(detail: "Missing fine adjustment controls.")
        }
        fine.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        addTick.tap()
        XCTAssertTrue(app.staticTexts["audio.mix.fadeIn.duration"].label.hasSuffix("1 tick"))
        app.buttons["audio.mix.apply"].tap()
        XCTAssertEqual(try result("fixture.audio.report", in: app), "Commit 1 · 0, 1, 0")
    }

    @MainActor
    func testTypedValuesPreviewCanonicalGainAndSourceTicksBeforeOneApply() throws {
        let app = try start()
        defer { cleanup(app) }
        try mount(app)
        try openMix(app)
        let field = app.textFields["audio.number.input"]
        let use = app.buttons["audio.number.use"]
        let preview = app.staticTexts["audio.number.preview"]
        let gain = app.buttons["audio.mix.gain.number"]
        guard gain.isHittable else { throw Failure(detail: "Missing numeric gain button.") }
        gain.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("101")
        XCTAssertFalse(use.isEnabled)
        XCTAssertTrue(app.staticTexts["audio.number.invalid"].waitForExistence(timeout: 5))
        app.buttons["dB"].tap()
        field.tap()
        field.typeText("-6")
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(preview.label.contains("50%"), preview.label)
        XCTAssertTrue(preview.label.contains("6.02"), preview.label)
        use.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["audio.mix.level"].label.contains("50%"))
        let fade = app.buttons["audio.mix.fadeIn.number"]
        for _ in 0..<4 {
            if fade.exists && fade.isHittable { break }
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.75))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.46))
            start.press(forDuration: 0.10, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        guard fade.isHittable else { throw Failure(detail: "Missing numeric fade button.") }
        fade.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.buttons["Seconds"].tap()
        field.tap()
        field.typeText("0,25")
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertTrue(preview.label.hasSuffix("150 ticks"), preview.label)
        screenshot("Quarter second fade preview", in: app)
        use.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        app.buttons["audio.mix.apply"].tap()
        XCTAssertEqual(try result("fixture.audio.report", in: app), "Commit 1 · 50, 150, 0")
    }

    @MainActor
    func testInheritedMixRequiresExplicitReanchor() throws {
        let app = try start()
        defer { cleanup(app) }
        try mount(app)
        try openMix(app, inherited: true)
        XCTAssertTrue(app.staticTexts["audio.mix.saved"].exists)
        let reanchor = app.buttons["audio.mix.reanchor"]
        if !reanchor.isHittable { app.swipeUp(velocity: .slow) }
        reanchor.tap()
        XCTAssertTrue(app.buttons["audio.mix.apply"].isEnabled)
        app.buttons["audio.mix.apply"].tap()
        XCTAssertEqual(try result("fixture.audio.report", in: app), "Commit 1 · 80, 150, 150")
    }
}
