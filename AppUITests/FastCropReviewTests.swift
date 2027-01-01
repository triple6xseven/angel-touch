import XCTest

/// The mounted reviews use a disposable real PNG queue; no Photos access or
/// saved project is necessary. Pixel checks are in the native render receipt.
final class FastCropReviewTests:XCTestCase {
    private func wait(_ message:String,timeout:TimeInterval=40,_ predicate:@escaping ()->Bool)->Bool {
        let condition=NSPredicate {_,_ in predicate()}
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:condition,object:nil)],timeout:timeout)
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
        guard wait("Paired review not mounted",{before.exists && after.exists && next.isEnabled && !previous.isEnabled}) else {return}
        let include=app.switches["fastcrop.review.include"]
        guard wait("Copy selection switch missing",{include.exists && include.isHittable && include.value as? String=="1"}) else {return}
        include.tap()
        guard wait("First crop remained included",{include.value as? String=="0"}) else {return}
        let pair=XCTAttachment(screenshot:app.screenshot());pair.name="Fast Crop · before and after";pair.lifetime = .keepAlways;add(pair)
        next.tap()
        guard wait("Original-only row not mounted",{before.exists && !after.exists && previous.isEnabled && !next.isEnabled}) else {return}
        let unchanged=XCTAttachment(screenshot:app.screenshot());unchanged.name="Fast Crop · unchanged original";unchanged.lifetime = .keepAlways;add(unchanged)
        previous.tap()
        guard wait("Paired row not restored",{before.exists && after.exists && next.isEnabled && !previous.isEnabled}) else {return}
        guard wait("Excluded selection did not persist across review navigation",{include.exists && include.value as? String=="0"}) else {return}
        let done=app.navigationBars["Review crops"].buttons["Done"]
        guard wait("Review close not reachable",{done.isHittable}) else {return}
        done.tap()
        guard wait("Queue not restored after review",{review.exists && !before.exists}) else {return}
        let save=app.buttons["fastcrop.save.selected"]
        guard wait("Excluded crop still offered for saving",{save.exists && !save.isEnabled}) else {return}
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.exists && second.exists,"Owned rows must remain reviewable")
        XCTAssertFalse(app.buttons["fastcrop.review.row.3"].exists,"Missing provider must not be reviewable")
    }
}
