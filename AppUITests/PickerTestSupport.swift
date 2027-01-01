import XCTest

/// A clean Simulator's Photos library is seeded by capture-simulator.sh
/// with a generated PNG and movie. These tests use the real system picker,
/// not injected provider objects or a preconstructed editor.
class PickerTestSupport: XCTestCase {
    func app() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--angel-picker-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        return app
    }

    func wait(_ message: String, app: XCUIApplication, timeout: TimeInterval = 60,
                      _ condition: @escaping () -> Bool) -> Bool {
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in condition() },object:nil)],timeout:timeout)
        if result != .completed {
            let frame = XCTAttachment(screenshot:app.screenshot())
            frame.name = message; frame.lifetime = .keepAlways; add(frame)
            let tree = XCTAttachment(string:app.debugDescription)
            tree.name = "Picker / editor accessibility hierarchy"; tree.lifetime = .keepAlways; add(tree)
            XCTFail(message)
        }
        return result == .completed
    }

    func choose(_ kind: String, multiple: Bool, app: XCUIApplication) -> Bool {
        // iOS 26 exposes PhotosUI thumbnails as Image rather than Cell or
        // Button (Build303's three retained accessibility trees). Restrict
        // that route to actual grid leaves; never tap a Home card or the
        // aggregate grid container whose label also lists media types.
        let match = NSPredicate(format:"label BEGINSWITH[c] %@", kind + ",")
        let images = app.images.matching(identifier:"PXGGridLayout-Info").matching(match)
        let cells = app.cells.matching(match)
        let buttons = app.buttons.matching(match)
        let candidates = [images.firstMatch, cells.firstMatch, buttons.firstMatch]
        func visibleChoice() -> XCUIElement? {
            candidates.first { $0.exists && $0.isHittable }
        }
        guard wait("System Photos picker did not expose a selectable \(kind)",app:app,{
            visibleChoice() != nil
        }), let choice = visibleChoice() else { return false }
        choice.tap()
        if multiple {
            // iOS 26 has a Done button (disabled before selection); earlier
            // PhotosUI versions expose Add. Require a live, enabled native
            // navigation action, not an arbitrary coordinate or app control.
            let confirmation = NSPredicate(format:"label ==[c] 'Done' OR label BEGINSWITH[c] 'Add'")
            let pickerBars = app.navigationBars.containing(.button, identifier:"Cancel")
            let confirm = pickerBars.buttons.matching(confirmation).firstMatch
            guard wait("System picker confirmation is unavailable",app:app,{
                confirm.exists && confirm.isHittable && confirm.isEnabled
            }) else {return false}
            confirm.tap()
        }
        return true
    }

    func projectIdentity(_ app: XCUIApplication, kind: String, clipCount: Int = 1) -> String? {
        let preview = app.buttons["preview.fullscreen"]
        let commit = app.buttons["home.import.commit"]
        // A truthful explicit review is allowed if the provider returns
        // while the app is not yet active. It must remain visible and require
        // at most one intentional Add tap.
        guard wait("No committed project or visible import review",app:app,timeout:120,{
            preview.exists || (commit.exists && commit.isHittable && commit.isEnabled)
        }) else {return nil}
        if !preview.exists && commit.exists && commit.isHittable { commit.tap() }
        guard wait("No committed \(kind) timeline after real picker",app:app,timeout:120,{
            guard preview.exists, let value=preview.value as? String else { return false }
            return value.hasPrefix("picker|") && value.hasSuffix("|"+kind+"|"+String(clipCount))
        }) else {return nil}
        return (preview.value as? String)?.split(separator:"|").dropFirst().first.map(String.init)
    }

    // A saved clip and a full-screen button can exist before AVPlayer is
    // ready (or after its item fails). Observe the public transport instead.
    func currentSeconds(_ app: XCUIApplication) -> Double? {
        let current = app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH 'Current time '")).firstMatch
        guard current.exists else {return nil}
        let parts = current.label.dropFirst("Current time ".count).split(separator:":")
        guard parts.count == 2 || parts.count == 3 else {return nil}
        let numbers = parts.compactMap {Double($0)}
        guard numbers.count == parts.count, numbers.allSatisfy({$0.isFinite && $0 >= 0}) else {return nil}
        return numbers.reduce(0) {$0 * 60 + $1}
    }

    func assertTransport(_ app: XCUIApplication, kind: String) -> Bool {
        let play = app.buttons["transport.playPause"]
        let retry = app.buttons["preview.retry"]
        guard wait("Persisted project has no usable preview transport",app:app,timeout:90,{
            play.exists && play.isHittable && play.isEnabled && !retry.exists && self.currentSeconds(app) != nil
        }) else {return false}
        // The known six-second movie has ample real time to witness actual
        // playback. Never infer playback from a changing button label alone.
        guard kind == "video" else {return true}
        guard let before = currentSeconds(app), play.label == "Play" else {
            XCTFail("Expected freshly opened paused movie");return false
        }
        play.tap()
        guard wait("Native movie clock never advanced after Play",app:app,timeout:30,{
            guard let now = self.currentSeconds(app) else {return false}
            return now > before + 0.15 && !retry.exists
        }) else {return false}
        // A short clip may finish naturally during a slow CI observation.
        if play.exists && play.isHittable && play.isEnabled && play.label == "Pause" {play.tap()}
        return wait("Native movie transport did not return to paused state",app:app,timeout:30,{
            play.exists && play.isEnabled && play.label != "Pause" && !retry.exists
        })
    }

    func home(_ app: XCUIApplication) -> Bool {
        let button = app.buttons["Home"]
        guard wait("Project library Home is not accessible",app:app,{button.isHittable}) else {return false}
        button.tap()
        return wait("Home Video Editor not mounted",app:app,{app.buttons["home.videoEditor"].isHittable})
    }

    func reopen(_ id: String, kind: String, app: XCUIApplication) -> Bool {
        let back = app.buttons["Back to Projects"]
        guard wait("Project navigation unavailable after import",app:app,{back.isHittable}) else {return false}
        back.tap()
        let row=app.buttons["project.open."+id]
        guard wait("Persisted project missing from library",app:app,{row.exists && row.isHittable}) else {return false}
        row.tap()
        guard projectIdentity(app,kind:kind)==id else {XCTFail("Reopened a different project");return false}
        return assertTransport(app,kind:kind)
    }

}
