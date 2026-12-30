// SPDX-License-Identifier: MIT
import XCTest

final class BackupInteractions: XCTestCase {
    @MainActor
    func testUnavailableOriginalsAndUnusedFilesInRussian() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["--originals", "-AppleLanguages", "(ru)", "-AppleLocale", "ru_RU"]
        app.launch()

        let open = app.buttons["backup.originals.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        open.tap()
        let all = app.descendants(matching: .any)
        let missing = all.matching(identifier: "backup.originals.row.1").firstMatch
        let largest = all.matching(identifier: "backup.originals.row.2").firstMatch
        let unused = all.matching(identifier: "backup.originals.row.3").firstMatch
        let unknown = all.matching(identifier: "backup.originals.row.4").firstMatch
        XCTAssertTrue(missing.waitForExistence(timeout: 6))
        XCTAssertEqual(missing.label, "offline-hero.mov")
        XCTAssertTrue((missing.value as? String)?.contains("Файл не найден") == true)
        XCTAssertTrue((missing.value as? String)?.contains("Клипов 2") == true)
        XCTAssertTrue(unknown.waitForExistence(timeout: 5))
        XCTAssertTrue((unknown.value as? String)?.contains("Размер недоступен") == true)
        XCTAssertFalse(largest.exists)
        XCTAssertFalse(app.buttons["backup.preflight.continue"].exists)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Unavailable originals in Russian"
        proof.lifetime = .keepAlways
        add(proof)

        app.buttons["backup.originals.filter.unused"].tap()
        XCTAssertTrue(unused.waitForExistence(timeout: 5))
        XCTAssertEqual(unused.label, "outtake.mov")
        XCTAssertTrue((unused.value as? String)?.contains("Клипов 0") == true)
        XCTAssertTrue(missing.waitForNonExistence(timeout: 5))
        XCTAssertTrue(unknown.exists)
        app.buttons["backup.originals.filter.all"].tap()
        XCTAssertTrue(largest.waitForExistence(timeout: 5))
        XCTAssertTrue((largest.value as? String)?.contains("8 МиБ") == true)
        XCTAssertLessThan(largest.frame.minY, unused.frame.minY)

        let done = app.buttons["backup.originals.done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 5))
        open.tap()
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertFalse(largest.exists)
    }

    @MainActor
    func testOriginalsSearchByByteCount() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["--originals", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let open = app.buttons["backup.originals.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        open.tap()
        let all = app.buttons["backup.originals.filter.all"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        all.tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("2097152")
        let elements = app.descendants(matching: .any)
        let result = elements.matching(identifier: "backup.originals.row.3").firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 6))
        XCTAssertEqual(result.label, "outtake.mov")
        XCTAssertTrue((result.value as? String)?.contains("2,097,152 B") == true)
        XCTAssertTrue(elements.matching(identifier: "backup.originals.row.2").firstMatch.waitForNonExistence(timeout: 5))
    }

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
