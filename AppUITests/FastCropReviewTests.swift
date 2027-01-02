import XCTest

/// The mounted reviews use a disposable real PNG queue; no Photos access or
/// saved project is necessary. Pixel checks are in the native render receipt.
final class FastCropReviewTests:XCTestCase {
    private func wait(_ message:String,timeout:TimeInterval=40,app:XCUIApplication?=nil,_ predicate:@escaping ()->Bool)->Bool {
        let condition=NSPredicate {_,_ in predicate()}
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:condition,object:nil)],timeout:timeout)
        if result != .completed, let app {
            let tree=app.debugDescription
            print("FAST_CROP_REVIEW_AX_FAILURE: \(message)\n\(tree)")
            let snapshot=XCTAttachment(screenshot:app.screenshot())
            snapshot.name="Fast Crop · failure · "+message;snapshot.lifetime = .keepAlways;add(snapshot)
            let hierarchy=XCTAttachment(string:tree)
            hierarchy.name="Fast Crop · accessibility hierarchy";hierarchy.lifetime = .keepAlways;add(hierarchy)
        }
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }

    func testNativeFastCropReviewNavigation() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-fast-crop-review-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let row=app.buttons["fastcrop.review.row.1"]
        let second=app.buttons["fastcrop.review.row.2"]
        let review=app.buttons["fastcrop.review.all"]
        guard wait("Real crop queue did not mount",timeout:100,{review.exists && review.isHittable}) else { return }
        review.tap()
        let before=app.descendants(matching:.any)["fastcrop.review.image.original"]
        let after=app.descendants(matching:.any)["fastcrop.review.image.cropped"]
        let previous=app.buttons["fastcrop.review.previous"],next=app.buttons["fastcrop.review.next"]
        let title=app.navigationBars["Review crops"]
        guard wait("Review sheet did not present",app:app,{title.exists && next.exists && previous.exists}) else {return}
        guard wait("Review preview did not finish loading",app:app,{
            !app.staticTexts["Preparing preview"].exists
                && !app.progressIndicators["Preparing preview"].exists
        }) else {return}
        XCTAssertFalse(app.staticTexts["Preview unavailable for this local photo"].exists,
                       "Local review fixture could not be decoded")
        guard wait("Original picture not mounted",app:app,{before.exists}) else {return}
        guard wait("Cropped picture not mounted",app:app,{after.exists}) else {return}
        XCTAssertTrue(next.isEnabled && !previous.isEnabled,"Paired first photo navigation state")
        XCTAssertFalse(before.frame.isEmpty,"Original picture has no frame")
        XCTAssertFalse(after.frame.isEmpty,"Cropped picture has no frame")
        XCTAssertFalse(before.frame.intersects(after.frame),"Paired pictures must own separate frames")
        let include=app.buttons["fastcrop.review.include"]
        guard wait("Copy selection button missing",{include.exists && include.isHittable && include.value as? String=="Included"}) else {return}
        include.tap()
        guard wait("First crop remained included",app:app,{include.value as? String=="Excluded"}) else {return}
        let pair=XCTAttachment(screenshot:app.screenshot());pair.name="Fast Crop · before and after";pair.lifetime = .keepAlways;add(pair)
        next.tap()
        guard wait("Original-only row not mounted",{before.exists && !after.exists && previous.isEnabled && !next.isEnabled}) else {return}
        let unchanged=XCTAttachment(screenshot:app.screenshot());unchanged.name="Fast Crop · unchanged original";unchanged.lifetime = .keepAlways;add(unchanged)
        previous.tap()
        guard wait("Paired row not restored",{before.exists && after.exists && next.isEnabled && !previous.isEnabled}) else {return}
        guard wait("Excluded selection did not persist across review navigation",app:app,{include.exists && include.value as? String=="Excluded"}) else {return}
        let done=app.buttons["fastcrop.review.close"]
        guard wait("Review close not reachable",app:app,{done.isHittable}) else {return}
        done.tap()
        guard wait("Queue not restored after review",app:app,{review.exists && review.isHittable && !before.exists && !title.exists}) else {return}
        // Repeat the same real presentation/dismissal without rebuilding the
        // queue. The earlier failure left the review accessibility surface
        // mounted after an actual Done tap.
        review.tap()
        guard wait("Second review did not mount",app:app,{done.isHittable && before.exists && after.exists}) else {return}
        guard wait("Second review lost copy selection",app:app,{include.value as? String=="Excluded"}) else {return}
        done.tap()
        guard wait("Second review did not restore queue",app:app,{review.isHittable && !title.exists && !before.exists}) else {return}
        let save=app.buttons["fastcrop.save.selected"]
        guard wait("Excluded crop still offered for saving",{save.exists && !save.isEnabled}) else {return}
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.exists && second.exists,"Owned rows must remain reviewable")
        XCTAssertFalse(app.buttons["fastcrop.review.row.3"].exists,"Missing provider must not be reviewable")
    }
}
