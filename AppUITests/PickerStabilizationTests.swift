import XCTest

final class PickerStabilizationTests: PickerTestSupport {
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
                  let id=projectIdentity(app,kind:assetKind),assertTransport(app,kind:assetKind),
                  reopen(id,kind:assetKind,app:app) else{return}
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
