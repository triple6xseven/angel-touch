// SPDX-License-Identifier: MIT
import XCTest

/// iPad Simulator. Inject events into the mounted workspace and observe
/// the player's clock, not the argument passed to its seek closure.
final class ReviewPlaybackInteractions: XCTestCase {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private let clock = "review.playback.clock"
    private let errorID = "review.playback.failure"

    @MainActor
    func testRealPlayerWithKeyboardAndPointer() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--review-playback", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        defer { cleanup(app) }
        do {
            // Use one staged import and one mounted player for the entire test.
            try waitForClock(app, expected: "Paused 9000", timeout: 95)
            try focusTimeline(app)
            try arrowsAndMarker(app)
            try timecode(app)
            try jog(app)
            try playback(app)
            try textFocus(app)
            capture(app, "Real playback and independent text focus")
            try compareReusedVideo(app)
        } catch {
            capture(app, "Playback failure")
            throw error
        }
    }

    @MainActor
    private func assertPosition(_ app: XCUIApplication, _ id: String, _ expected: String) throws {
        let control = app.descendants(matching: .any)[id]
        let value = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: control)
        guard XCTWaiter.wait(for: [value], timeout: 6) == .completed else {
            throw Failure(detail: "\(id) expected accessibility position \(expected), saw \(control.debugDescription)")
        }
    }

    @MainActor
    private func arrowsAndMarker(_ app: XCUIApplication) throws {
        for _ in 0..<3 { app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: []) }
        try waitForClock(app, expected: "Paused 9060")
        try assertPosition(app, "timeline.ruler", "00:00:15:03")
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        try waitForClock(app, expected: "Paused 9040")
        try assertPosition(app, "timeline.ruler", "00:00:15:02")
        app.typeKey(XCUIKeyboardKey.rightArrow, modifierFlags: .shift)
        try waitForClock(app, expected: "Paused 9640")
        app.typeKey("m", modifierFlags: [])
        let markers = app.staticTexts["review.playback.markers"]
        guard markers.wait(for: \.label, toEqual: "Markers 1 at 9640", timeout: 6) else {
            throw Failure(detail: "M did not mark the player's settled time.")
        }
    }

    @MainActor
    private func timecode(_ app: XCUIApplication) throws {
        let previous = try seekCount(app)
        app.typeKey("g", modifierFlags: [])
        let field = app.textFields["timecode.value"]
        guard field.waitForExistence(timeout: 6) else { throw Failure(detail: "G did not open timecode.") }
        field.tap()
        field.typeText("1500")
        // While the field owns focus the arrow belongs to its caret.
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        let submit = app.buttons["timecode.go"]
        guard submit.isEnabled else { throw Failure(detail: "The timecode field did not accept 15:00.") }
        submit.tap()
        guard field.waitForNonExistence(timeout: 6) else { throw Failure(detail: "Timecode did not close.") }
        try waitForClock(app, expected: "Paused 9000")
        XCTAssertEqual(try seekCount(app), previous + 1, "Only Go should move the player.")
    }

    @MainActor
    private func jog(_ app: XCUIApplication) throws {
        try focusTimeline(app)
        app.typeKey("j", modifierFlags: [])
        let dial = app.descendants(matching: .any)["timeline.jog"]
        guard dial.waitForExistence(timeout: 6) else { throw Failure(detail: "J did not reveal the dial.") }
        dial.rightClick()
        let next = app.buttons["Forward five steps"]
        guard next.waitForExistence(timeout: 6) else { throw Failure(detail: "Missing pointer context menu.") }
        next.tap()
        try waitForClock(app, expected: "Paused 9100")
        try assertPosition(app, "timeline.jog", "00:00:15:05")
        try assertPosition(app, "timeline.ruler", "00:00:15:05")
        let point = dial.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        var previous = 9_100
        var moves: [Int] = []
        for delta in [-200.0, 200.0] {
            point.hover()
            point.scroll(byDeltaX: CGFloat(delta), deltaY: 0)
            let current = try waitForClock(app, prefix: "Paused ", excluding: "Paused \(previous)")
            XCTAssertTrue((1..<18_000).contains(current))
            XCTAssertTrue(current.isMultiple(of: 20), "Pointer stopped outside the composition grid.")
            moves.append(current - previous)
            previous = current
        }
        // Natural scrolling may invert the sign, but not both directions.
        XCTAssertLessThan(moves[0] * moves[1], 0)
        capture(app, "Native player after keyboard and pointer jog")
        try focusTimeline(app)
        app.typeKey("j", modifierFlags: [])
        guard dial.waitForNonExistence(timeout: 6) else { throw Failure(detail: "J did not close the dial.") }
    }

    @MainActor
    private func playback(_ app: XCUIApplication) throws {
        try focusTimeline(app)
        var previous = try waitForClock(app, prefix: "Paused ")
        for pauseWithK in [true, false] {
            app.typeKey(XCUIKeyboardKey.space, modifierFlags: [])
            let playing = try waitForClock(app, prefix: "Playing ")
            XCTAssertGreaterThan(playing, previous, "Positive rate must advance the clock.")
            if pauseWithK { app.typeKey("k", modifierFlags: []) }
            else { app.typeKey(XCUIKeyboardKey.space, modifierFlags: []) }
            let paused = try waitForClock(app, prefix: "Paused ")
            XCTAssertGreaterThanOrEqual(paused, playing)
            XCTAssertLessThan(paused, 18_000, "Natural end of media is not a keyboard pause.")
            previous = paused
        }
    }

    @MainActor
    private func textFocus(_ app: XCUIApplication) throws {
        let before = try waitForClock(app, prefix: "Paused ")
        let seeks = try seekCount(app)
        let note = app.textFields["review.playback.note"]
        note.tap()
        try waitForFocus(app, value: "Off")
        app.typeKey("m", modifierFlags: [])
        app.typeKey("g", modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.space, modifierFlags: [])
        app.typeKey("k", modifierFlags: [])
        app.typeKey("j", modifierFlags: [])
        app.typeKey(XCUIKeyboardKey.leftArrow, modifierFlags: [])
        app.typeKey("x", modifierFlags: [])
        XCTAssertEqual(note.value as? String, "mg kxj")
        XCTAssertFalse(app.textFields["timecode.value"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["timeline.jog"].exists)
        XCTAssertEqual(app.staticTexts["review.playback.markers"].label, "Markers 1 at 9640")
        XCTAssertEqual(try seekCount(app), seeks)
        try waitForClock(app, expected: "Paused \(before)")
    }

    @MainActor
    private func compareReusedVideo(_ app: XCUIApplication) throws {
        try focusTimeline(app)
        let previous = try seekCount(app)
        app.typeKey("r", modifierFlags: .shift)
        let reuse = app.buttons["review.category.repeatedVideo"]
        guard reuse.waitForExistence(timeout: 6) else { throw Failure(detail: "Review did not open.") }
        reuse.tap()
        let earlier = app.buttons["review.jump.repeatedVideo.0.600.with.0.3600"]
        guard earlier.waitForExistence(timeout: 6) else { throw Failure(detail: "No trimmed comparison.") }
        earlier.tap()
        // The host first selects the earlier clip at 0. Only after that
        // seek finishes can the workspace travel to the offset at 600.
        try waitForClock(app, expected: "Paused 600")
        XCTAssertEqual(try seekCount(app), previous + 2)
        capture(app, "First use of the trimmed recording at the shared offset")
    }

    @MainActor
    private func focusTimeline(_ app: XCUIApplication) throws {
        let button = app.buttons["timeline.keyboard"]
        guard button.waitForExistence(timeout: 6) else { throw Failure(detail: "No timeline focus control.") }
        if button.value as? String != "Active" { button.click() }
        try waitForFocus(app, value: "Active")
    }

    @MainActor
    private func waitForFocus(_ app: XCUIApplication, value: String) throws {
        let button = app.buttons["timeline.keyboard"]
        let state = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: button)
        guard XCTWaiter.wait(for: [state], timeout: 6) == .completed else {
            throw Failure(detail: "Keyboard focus did not become \(value).")
        }
    }

    @MainActor
    private func seekCount(_ app: XCUIApplication) throws -> Int {
        let text = app.staticTexts["review.playback.seeks"].label
        return try XCTUnwrap(Int(text.dropFirst("Seeks ".count)))
    }

    @MainActor
    @discardableResult
    private func waitForClock(_ app: XCUIApplication, expected: String? = nil,
                              prefix: String = "", excluding: String = "", timeout: TimeInterval = 15) throws -> Int {
        let match = expected.map { NSPredicate(format: "identifier == %@ AND label == %@", clock, $0) }
            ?? NSPredicate(format: "identifier == %@ AND label BEGINSWITH %@ AND label != %@", clock, prefix, excluding)
        let result = NSCompoundPredicate(orPredicateWithSubpredicates: [
            match, NSPredicate(format: "identifier == %@", errorID)
        ])
        let marker = app.staticTexts.matching(result).firstMatch
        guard marker.waitForExistence(timeout: timeout) else {
            let status = app.staticTexts[clock]
            let why = status.exists ? status.label : "No playback host"
            let details = app.staticTexts["review.playback.details"]
            let reading = details.exists ? details.label : ""
            throw Failure(detail: "Waiting for \(expected ?? prefix) after \(excluding). Last clock \(why). \(reading)")
        }
        let failure = app.staticTexts[errorID]
        if failure.exists { throw Failure(detail: failure.label) }
        let text = marker.label
        print("[ReviewPlayback] \(text)")
        return try XCTUnwrap(text.split(separator: " ").last.flatMap { Int($0) })
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    @MainActor
    private func cleanup(_ app: XCUIApplication) {
        let cleaned = app.staticTexts["review.playback.cleaned"]
        if cleaned.exists { return }
        let cancel = app.buttons["Cancel"]
        if app.textFields["timecode.value"].exists, cancel.exists, cancel.isHittable { cancel.tap() }
        if app.buttons["Forward five steps"].exists { app.typeKey(XCUIKeyboardKey.escape, modifierFlags: []) }
        let discard = app.buttons["review.playback.cleanup"]
        guard discard.waitForExistence(timeout: 5), discard.isHittable else {
            if !cleaned.exists { XCTFail("Could not verify removal of the generated import.") }
            return
        }
        discard.tap()
        XCTAssertTrue(cleaned.waitForExistence(timeout: 6), "The generated import was not removed.")
    }
}
