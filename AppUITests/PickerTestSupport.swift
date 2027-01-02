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
        // Build303 and Build304 expose the remote PhotosUI grid in the
        // actual accessibility tree, but the leaves are not hittable via
        // XCUIElement. Use observed, bounded grid geometry instead of
        // repeating an inaccessible element lookup or hardcoding pixels.
        func tap(_ rect: CGRect, in window: CGRect) {
            app.coordinate(withNormalizedOffset: CGVector(
                dx:(rect.midX-window.minX)/window.width,
                dy:(rect.midY-window.minY)/window.height)).tap()
        }
        var observed: SystemPickerSnapshot?
        guard wait("System Photos picker did not expose a selectable \(kind)",app:app,timeout:90,{
            observed = SystemPickerSnapshot(app.debugDescription,kind:kind)
            return observed?.choice != nil
        }), let snapshot=observed,let choice=snapshot.choice else {return false}
        let evidence = XCTAttachment(screenshot:app.screenshot())
        evidence.name = "Real system picker before choosing \(kind)"
        evidence.lifetime = .keepAlways; add(evidence)
        tap(choice,in:snapshot.window)
        if multiple {
            guard wait("System picker confirmation is unavailable",app:app,timeout:90,{
                observed = SystemPickerSnapshot(app.debugDescription,kind:kind)
                return observed?.confirmation != nil
            }), let confirmed=observed,let action=confirmed.confirmation else {return false}
            tap(action,in:confirmed.window)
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

    func assertTransport(_ app: XCUIApplication, kind: String, requireStill: Bool = false) -> Bool {
        // Preserve the qualified ordinary-picker behavior; upgrade tests
        // additionally require a usable still-preview transport.
        guard kind == "video" || requireStill else {return true}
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
