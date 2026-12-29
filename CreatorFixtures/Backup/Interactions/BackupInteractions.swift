// SPDX-License-Identifier: MIT
import XCTest

final class BackupInteractions: XCTestCase {
    @MainActor
    func testBackupBoundariesAndSingleConfirmation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let next = app.buttons["backup.fixture.next"]
        let confirmations = app.staticTexts["backup.fixture.confirmations"]
        let create = app.buttons["backup.preflight.continue"]
        let retry = app.buttons["backup.preflight.retry"]
        let all = app.descendants(matching: .any)

        func checkCount(_ count: Int) {
            XCTAssertTrue(confirmations.wait(for: \.label, toEqual: "Preview only · \(count) confirmations",
                                             timeout: 5))
        }

        func reveal(_ element: XCUIElement) {
            for _ in 0..<3 {
                if element.exists && element.isHittable { return }
                app.swipeUp()
            }
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 3))
        }

        func checkReport(_ measurement: String, issue: String? = nil) {
            // Adjacent samples can share a status. Wait for the new report's own
            // measurement before inspecting any controls from a previous attempt.
            let row = all.matching(NSPredicate(format: "label CONTAINS %@ OR value == %@",
                                               measurement, measurement)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 30), "Missing report value \(measurement)")
            let status = issue == nil ? "Within backup limits" : "Backup needs attention"
            let result = all.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                  "backup.preflight.result", status)).firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 5), "Expected \(status) for \(measurement)")

            if let issue {
                let advice = all.matching(identifier: "backup.preflight.issue." + issue).firstMatch
                reveal(advice)
                XCTAssertFalse(advice.label.isEmpty)
                XCTAssertFalse(create.exists, "Unexpected confirmation for \(issue)")
            } else {
                reveal(create)
                XCTAssertEqual(create.label, "Create editable backup")
                XCTAssertTrue(create.wait(for: \.isEnabled, toEqual: true, timeout: 5))
            }
            reveal(retry)
            XCTAssertEqual(retry.label, "Check again")
            XCTAssertTrue(retry.isEnabled)
            if issue != nil { XCTAssertFalse(create.exists) }
        }

        XCTAssertTrue(next.waitForExistence(timeout: 12))
        XCTAssertEqual(next.label, "Next")
        checkReport("512 / 512")
        checkCount(0)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        create.doubleTap()
        checkCount(1)
        XCTAssertTrue(create.exists)
        XCTAssertFalse(create.isEnabled)
        retry.tap()
        checkReport("512 / 512")
        checkCount(1)
        create.tap()
        checkCount(2)
        XCTAssertFalse(create.isEnabled)

        next.tap()
        checkReport("513 / 512", issue: "originalCount")
        next.tap()
        checkReport("4,294,967,296 B")
        next.tap()
        checkReport("4,294,967,297 B", issue: "payload")
        next.tap()
        checkReport("8,388,608 B")
        next.tap()
        checkReport("8,388,609 B", issue: "manifest")
        next.tap()
        checkReport("Unverified originals", issue: "unknown")
        checkCount(2)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)

        let refusal = XCTAttachment(screenshot: app.screenshot())
        refusal.name = "Unknown original size"
        refusal.lifetime = .keepAlways
        add(refusal)
        next.tap()
        checkReport("512 / 512")
        checkCount(2)
    }
}
