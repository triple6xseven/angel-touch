import XCTest

/// A clean Simulator's Photos library is seeded by capture-simulator.sh
/// with a generated PNG and movie. These tests use the real system picker,
/// not injected provider objects or a preconstructed editor.
final class PickerStabilizationTests: XCTestCase {
    private func app() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--angel-picker-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        return app
    }

    private func wait(_ message: String, app: XCUIApplication, timeout: TimeInterval = 60,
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

    private func choose(_ kind: String, multiple: Bool, app: XCUIApplication) -> Bool {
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

    private func projectIdentity(_ app: XCUIApplication, kind: String) -> String? {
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
            return value.hasPrefix("picker|") && value.hasSuffix("|"+kind+"|1")
        }) else {return nil}
        return (preview.value as? String)?.split(separator:"|").dropFirst().first.map(String.init)
    }

    // A saved clip and a full-screen button can exist before AVPlayer is
    // ready (or after its item fails). Observe the public transport instead.
    private func currentSeconds(_ app: XCUIApplication) -> Double? {
        let current = app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH 'Current time '")).firstMatch
        guard current.exists else {return nil}
        let parts = current.label.dropFirst("Current time ".count).split(separator:":")
        guard parts.count == 2 || parts.count == 3 else {return nil}
        let numbers = parts.compactMap {Double($0)}
        guard numbers.count == parts.count, numbers.allSatisfy({$0.isFinite && $0 >= 0}) else {return nil}
        return numbers.reduce(0) {$0 * 60 + $1}
    }

    private func assertTransport(_ app: XCUIApplication, kind: String) -> Bool {
        guard kind == "video" else {return true}
        let play = app.buttons["transport.playPause"]
        let retry = app.buttons["preview.retry"]
        guard wait("Persisted project has no usable preview transport",app:app,timeout:90,{
            play.exists && play.isHittable && play.isEnabled && !retry.exists && self.currentSeconds(app) != nil
        }) else {return false}
        // The known six-second movie has ample real time to witness actual
        // playback. Never infer playback from a changing button label alone.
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

    private func home(_ app: XCUIApplication) -> Bool {
        let button = app.buttons["Home"]
        guard wait("Project library Home is not accessible",app:app,{button.isHittable}) else {return false}
        button.tap()
        return wait("Home Video Editor not mounted",app:app,{app.buttons["home.videoEditor"].isHittable})
    }

    private func reopen(_ id: String, kind: String, app: XCUIApplication) -> Bool {
        let back = app.buttons["Back to Projects"]
        guard wait("Project navigation unavailable after import",app:app,{back.isHittable}) else {return false}
        back.tap()
        let row=app.buttons["project.open."+id]
        guard wait("Persisted project missing from library",app:app,{row.exists && row.isHittable}) else {return false}
        row.tap()
        guard projectIdentity(app,kind:kind)==id else {XCTFail("Reopened a different project");return false}
        return assertTransport(app,kind:kind)
    }

    private func savedProjectCount(_ app: XCUIApplication) -> Int? {
        let projects = app.buttons["Projects"]
        guard wait("Home Projects unavailable", app:app, { projects.isHittable }) else { return nil }
        projects.tap()
        let count = app.staticTexts.matching(NSPredicate(format:"label BEGINSWITH 'Saved projects: '")).firstMatch
        guard wait("Saved project count unavailable", app:app, { count.exists }) else { return nil }
        guard let value = Int(count.label.dropFirst("Saved projects: ".count)), value >= 0 else {
            XCTFail("Project count is not a nonnegative integer: " + count.label)
            return nil
        }
        return value
    }

    private func cancelHomePicker(_ app: XCUIApplication) -> Bool {
        let entry = app.buttons["home.videoEditor"]
        guard wait("Home Video Editor cannot open picker", app:app, { entry.isHittable && entry.isEnabled }) else { return false }
        entry.tap()
        var observed: SystemPickerSnapshot?
        // The real remote picker uses coordinate geometry when XCUI elements
        // themselves are not hittable. Never assume a fixed Cancel position.
        guard wait("System Photos Cancel is unavailable", app:app, timeout:90, {
            observed = SystemPickerSnapshot(app.debugDescription, kind:"Video")
            return observed?.cancellation != nil
        }) else { return false }
        guard let snapshot = observed, let action = snapshot.cancellation else {
            XCTFail("Observed Cancel geometry vanished")
            return false
        }
        app.coordinate(withNormalizedOffset:CGVector(
            dx:(action.midX-snapshot.window.minX)/snapshot.window.width,
            dy:(action.midY-snapshot.window.minY)/snapshot.window.height)).tap()
        return wait("Cancelling Photos left Home blocked or opened an unwanted draft", app:app, timeout:60, {
            entry.isHittable && entry.isEnabled &&
            !app.buttons["preview.fullscreen"].exists &&
            !app.buttons["home.import.commit"].exists &&
            SystemPickerSnapshot(app.debugDescription, kind:"Video") == nil
        })
    }

    func testNativeVideoEditorRealPhotoAndVideoImportReopen() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=app()
        app.launch()
        for (pickerKind, assetKind) in [("Photo","image"),("Video","video")] {
            // Cancel before importing each media kind. Compare the actual
            // persisted library count before/after, then retry from Home.
            guard let before = savedProjectCount(app), home(app),
                  cancelHomePicker(app),
                  let after = savedProjectCount(app) else {return}
            XCTAssertEqual(after,before,"Cancelling a real picker must not save an empty project.")
            guard home(app) else {return}
            let entry=app.buttons["home.videoEditor"]
            guard wait("Home Video Editor missing",app:app,{entry.isHittable}) else{return}
            entry.tap()
            guard choose(pickerKind,multiple:true,app:app),
                  let id=projectIdentity(app,kind:assetKind),assertTransport(app,kind:assetKind),reopen(id,kind:assetKind,app:app) else{return}
            // A fresh app process must still locate the saved draft.
            app.terminate();app.launch()
            let projects=app.buttons["Projects"]
            guard wait("Projects missing after relaunch",app:app,{projects.isHittable}) else{return}
            projects.tap()
            let row=app.buttons["project.open."+id]
            guard wait("Saved draft was lost on relaunch",app:app,{row.isHittable}) else{return}
            row.tap()
            guard projectIdentity(app,kind:assetKind)==id else {XCTFail("Wrong reopened draft");return}
            guard assertTransport(app,kind:assetKind) else{return}
            app.buttons["Back to Projects"].tap()
            guard home(app), let saved = savedProjectCount(app) else{return}
            XCTAssertEqual(saved,before + 1,"Exactly one new project must be saved after retry.")
            guard home(app) else{return}
        }
    }

    func testNativeFastCropStartStaysVisible() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=app(); app.launch()
        let entry=app.buttons["home.fastcrop"]
        guard wait("Home Fast Crop entry missing",app:app,{entry.exists}) else{return}
        for _ in 0..<4 where !entry.isHittable { app.swipeUp() }
        entry.tap()
        let filter=app.buttons["All images"]
        guard wait("Image filter not reachable",app:app,{filter.isHittable}) else{return}
        filter.tap()
        let choosePhoto=app.buttons.matching(NSPredicate(format:"label BEGINSWITH[c] 'Choose photos'")).firstMatch
        guard wait("Fast Crop photo picker missing",app:app,{choosePhoto.isHittable}) else{return}
        choosePhoto.tap()
        guard choose("Photo",multiple:true,app:app) else{return}
        let start=app.buttons["fastcrop.start"]
        guard wait("Check photos action not available",app:app,{start.isHittable && start.isEnabled}) else{return}
        start.tap()
        let noBorder=app.staticTexts["fastcrop.noBorders"]
        guard wait("Queue disappeared instead of showing the actual no-border result",app:app,timeout:120,{
            app.navigationBars["Fast crop"].exists && noBorder.exists && noBorder.label.contains("1")
        }) else{return}
        app.buttons["fastcrop.close"].tap()
        for _ in 0..<4 where !entry.isHittable { app.swipeUp() }
        guard wait("Completed queue disappeared from Home",app:app,{entry.isHittable && entry.label.contains("1/1")}) else{return}
        entry.tap()
        XCTAssertTrue(noBorder.waitForExistence(timeout:30))
        XCTAssertTrue(noBorder.label.contains("1"))
        XCTAssertFalse(app.buttons["fastcrop.save.selected"].exists,"No border must not offer a fake crop save.")
    }

    func testNativePhotoProjectSaveFromLibrary() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=app(); app.launch()
        let projects=app.buttons["Projects"]
        guard wait("Projects missing",app:app,{projects.isHittable}) else{return}
        projects.tap()
        let studio=app.buttons["Photo studio"]
        guard wait("Photo Studio missing in library",app:app,{studio.isHittable}) else{return}
        studio.tap()
        let choosePhoto=app.buttons["Choose from Photos"]
        guard wait("Photo Studio picker unavailable",app:app,{choosePhoto.isHittable}) else{return}
        choosePhoto.tap()
        guard choose("Photo",multiple:false,app:app) else{return}
        let export=app.buttons["Export photo"]
        guard wait("Real photo did not reach Studio export",app:app,timeout:120,{export.isHittable && export.isEnabled}) else{return}
        export.tap()
        let save=app.buttons["photo.export.project"]
        guard wait("Explicit Save a photo project action missing",app:app,timeout:120,{save.isHittable && save.isEnabled}) else{return}
        save.tap()
        guard let id=projectIdentity(app,kind:"image") else{return}
        XCTAssertTrue(reopen(id,kind:"image",app:app))
    }
}
