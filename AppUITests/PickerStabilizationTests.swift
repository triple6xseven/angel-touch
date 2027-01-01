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
        return true
    }

    func testNativeVideoEditorRealPhotoAndVideoImportReopen() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=app()
        app.launch()
        for (pickerKind, assetKind) in [("Photo","image"),("Video","video")] {
            let entry=app.buttons["home.videoEditor"]
            guard wait("Home Video Editor missing",app:app,{entry.isHittable}) else{return}
            entry.tap()
            guard choose(pickerKind,multiple:true,app:app),
                  let id=projectIdentity(app,kind:assetKind),reopen(id,kind:assetKind,app:app) else{return}
            // A fresh app process must still locate the saved draft.
            app.terminate();app.launch()
            let projects=app.buttons["Projects"]
            guard wait("Projects missing after relaunch",app:app,{projects.isHittable}) else{return}
            projects.tap()
            let row=app.buttons["project.open."+id]
            guard wait("Saved draft was lost on relaunch",app:app,{row.isHittable}) else{return}
            row.tap()
            guard projectIdentity(app,kind:assetKind)==id else {XCTFail("Wrong reopened draft");return}
            app.buttons["Back to Projects"].tap()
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
