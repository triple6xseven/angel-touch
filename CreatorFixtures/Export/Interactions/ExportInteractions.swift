// SPDX-License-Identifier: MIT
import Foundation
import XCTest

final class ExportInteractions: XCTestCase {
    @MainActor
    func testRussianFormatPickerKeepsQueueIdentityAndCancelSelection() throws {
        let run = ExportDriver(self, mode: "mounted", language: "ru", locale: "ru_RU")
        try run.tap("fixture.open")
        try run.expect(run.button("export.formats"), label: "Выбрать форматы")
        try run.tap("export.formats")
        try run.tap("Квадрат")
        try run.expect(run.button("export.apply"), label: "Выбрать: 2")
        try run.tap("Отмена")
        try run.tap("Готово")
        try run.expect(run.text("fixture.next"), label: "Original")

        try run.tap("fixture.open")
        try run.tap("export.formats")
        try run.tap("Квадрат")
        try run.tap("export.apply")
        try run.tap("Готово")
        try run.expect(run.text("fixture.next"), label: "Original + Square")
    }

    @MainActor
    func testNativeExportStudioSmoke() throws {
        let run = ExportDriver(self, mode: "smoke")
        try run.report("EXPORT_STUDIO_V1", timeout: 180)
    }

    @MainActor
    func testMountedExportStudio() throws {
        let run = ExportDriver(self, mode: "mounted")
        try run.tap("fixture.open")
        try run.tap("export.formats")
        let name = run.app.textFields.firstMatch
        try run.reveal(name, "Preset name", scroll: .up)
        name.tap()
        name.typeText("Draft\n")
        try run.tap("Save preset", scroll: .up)
        try run.tap("Draft", scroll: .down)
        try run.expect(run.button("export.apply"), label: "Use 2")
        run.capture("Original and Draft selected")
        try run.tap("export.apply")
        try run.tap("Done")
        try run.expect(run.text("fixture.next"), label: "Original + Draft")

        // The first worker waits for this real control, so fast simulators
        // cannot finish both movies before the test presses Pause.
        try run.tap("fixture.submit")
        try run.tap("export.pause")
        try run.expect(run.button("export.pause"), label: "Resume queue")
        run.capture("Pause after current job")
        try run.tap("Done")
        try run.expect(run.text("fixture.status"),
                       label: "completed,waiting | held=true running=true paused=true released=0", timeout: 60)
        guard !run.button("fixture.submit").isEnabled else {
            throw run.problem("A second submission was enabled during the paused batch")
        }
        try run.tap("fixture.edit")
        try run.expect(run.button("fixture.edit"), label: "Canvas 360×200")
        try run.tap("fixture.open")
        try run.tap("export.pause")
        try run.tap("Done")
        try run.expect(run.text("fixture.status"),
                       label: "completed,completed | held=false running=false paused=false released=1", timeout: 80)

        try run.tap("fixture.open")
        try run.reveal(run.text("Saved source snapshot"), "Earlier snapshot label", scroll: .up)
        run.capture("History after the live canvas edit")
        try run.tap("export.variants", scroll: .up)
        try run.tap("Square")
        try run.expect(run.button("export.apply"), label: "Queue 1")
        try run.tap("export.apply")
        try run.tap("Done")
        try run.expect(run.text("fixture.status"),
                       label: "completed,completed,waiting | held=false running=false paused=false released=1")
        try run.tap("fixture.submit")
        try run.expect(run.text("fixture.status"),
                       label: "completed,completed,completed,completed | held=false running=false paused=false released=2",
                       timeout: 120)
        try run.tap("fixture.verify")
        try run.report("EXPORT_STUDIO_MOUNTED_V1")
    }

    @MainActor
    func testReorderPausedRetryAndVariant() throws {
        let run = ExportDriver(self, mode: "order")
        try run.tap("fixture.open")
        try run.expect(run.button("export.pause"), label: "Allow the next background export")
        let down = run.button("export.move.down.1")
        try run.reveal(down, "First waiting job", scroll: .up)
        try run.expect(down, label: "Move Square down in the queue")
        let top = run.button("export.move.up.1")
        guard top.exists, !top.isEnabled, down.isEnabled else { throw run.problem("Wrong first-row controls") }
        try run.tap("export.move.down.1")
        try run.expect(down, label: "Move Original down in the queue")

        let up = run.button("export.move.up.2")
        try run.reveal(up, "Last waiting job", scroll: .up)
        try run.expect(up, label: "Move Square up in the queue")
        let bottom = run.button("export.move.down.2")
        guard bottom.exists, !bottom.isEnabled, up.isEnabled else { throw run.problem("Wrong last-row controls") }
        try run.tap("export.move.up.2")
        try run.expect(up, label: "Move Original up in the queue")
        try run.tap("export.move.up.2", scroll: .up)
        try run.expect(up, label: "Move Square up in the queue")
        run.capture("Paused retry moved after the variant")
        try run.tap("Done")
        try run.expect(run.text("fixture.status"), label: "waiting,retrying | held=false running=false paused=true released=0")
        try run.tap("fixture.verify")
        try run.report("EXPORT_STUDIO_ORDER_V1")
    }

    @MainActor
    func testMountedJournalRecovery() throws {
        let run = ExportDriver(self, mode: "recovery")
        try run.tap("fixture.open")
        try run.tap("export.recover")
        run.capture("Recovery confirmation")
        try run.tap("Preserve and restart")
        try run.reveal(run.button("export.formats"), "Recovered queue controls")
        try run.tap("Done")
        try run.tap("fixture.verify")
        try run.report("EXPORT_STUDIO_RECOVERY_V1")
    }
}

@MainActor
private struct ExportDriver {
    enum Scroll { case up, down }
    let test: XCTestCase
    let app: XCUIApplication
    let mode: String

    init(_ test: XCTestCase, mode: String, language: String = "en", locale: String = "en_US") {
        self.test = test
        self.mode = mode
        app = XCUIApplication()
        test.continueAfterFailure = false
        app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", locale]
        app.launchEnvironment["EXPORT_FIXTURE"] = mode
        app.launch()
    }

    func button(_ name: String) -> XCUIElement { app.buttons.matching(identifier: name).firstMatch }
    func text(_ name: String) -> XCUIElement { app.staticTexts.matching(identifier: name).firstMatch }

    func tap(_ name: String, scroll: Scroll? = nil) throws {
        let item = button(name)
        try reveal(item, name, scroll: scroll)
        guard item.isEnabled else { throw problem("Disabled button \(name)") }
        item.tap()
    }

    func reveal(_ item: XCUIElement, _ name: String, scroll: Scroll? = nil) throws {
        if item.waitForExistence(timeout: scroll == nil ? 15 : 3),
           item.wait(for: \.isHittable, toEqual: true, timeout: 2) { return }
        if let scroll {
            for _ in 0..<3 {
                if text("fixture.report").exists { break }
                switch scroll {
                case .up: app.swipeUp()
                case .down: app.swipeDown()
                }
                if item.waitForExistence(timeout: 2),
                   item.wait(for: \.isHittable, toEqual: true, timeout: 1) { return }
            }
        }
        throw problem("Cannot reach \(name) | exists=\(item.exists)")
    }

    func expect(_ item: XCUIElement, label: String, timeout: TimeInterval = 15) throws {
        guard item.waitForExistence(timeout: 10) else { throw problem("Missing element for \(label)") }
        let deadline = Date().addingTimeInterval(timeout)
        while item.exists && deadline.timeIntervalSinceNow > 0 {
            if item.wait(for: \.label, toEqual: label, timeout: 2) { return }
            // Surface a native failure immediately instead of consuming the
            // entire encode timeout after the harness replaced its controls.
            if text("fixture.report").exists { break }
        }
        let actual = item.exists ? item.label : "element disappeared"
        throw problem("Expected \(label) | observed \(actual)")
    }

    func report(_ prefix: String, timeout: TimeInterval = 20) throws {
        let result = text("fixture.report")
        guard result.waitForExistence(timeout: timeout) else {
            throw problem("No final report after \(timeout)s")
        }
        let proof = result.label
        guard proof.hasPrefix(prefix) else { throw problem("Unexpected native report | \(proof)") }
        print(proof)
        attach(XCTAttachment(string: proof), name: prefix)
    }

    func problem(_ reason: String) -> NSError {
        let visible = ["fixture.report", "fixture.status", "fixture.next"].compactMap { key -> String? in
            let value = text(key)
            return value.exists ? "\(key)=\(value.label)" : nil
        }
        let detail = (["EXPORT_STUDIO_XCUITEST_FAILURE [\(mode)]", reason] + visible).joined(separator: " | ")
        print(detail)
        attach(XCTAttachment(string: detail + "\n" + app.debugDescription), name: "\(mode) failure and UI hierarchy")
        attach(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), name: "\(mode) failure")
        return NSError(domain: "Angel.ExportInteractions", code: 1, userInfo: [NSLocalizedDescriptionKey: detail])
    }

    func capture(_ name: String) {
        attach(XCTAttachment(screenshot: app.screenshot()), name: name)
    }

    private func attach(_ attachment: XCTAttachment, name: String) {
        attachment.name = name
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }
}
