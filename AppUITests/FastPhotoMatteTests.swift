import XCTest

final class FastPhotoMatteTests:XCTestCase {
    private func wait(_ message:String,app:XCUIApplication,timeout:TimeInterval=40,_ predicate:@escaping ()->Bool)->Bool {
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:NSPredicate{_,_ in predicate()},object:nil)],timeout:timeout)
        if result != .completed {
            let evidence=XCTAttachment(screenshot:app.screenshot());evidence.name=message;evidence.lifetime = .keepAlways;add(evidence)
            let tree=XCTAttachment(string:app.debugDescription);tree.name="Fast Photo accessibility";tree.lifetime = .keepAlways;add(tree)
        }
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }
    func testNativeFastPhotoMatteAndManualGuide() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        defer {XCUIDevice.shared.orientation = .portrait}
        let app=XCUIApplication()
        app.launchArguments=["--angel-fastphoto-matte-ui-test","-angel.notice.autoHide","NO","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let manual=app.buttons["fastphoto.manualCrop"],auto=app.buttons["fastphoto.autoCrop"]
        guard wait("Both crop actions must be visible",app:app,timeout:100,{manual.isHittable && manual.isEnabled && auto.isHittable && auto.isEnabled}) else {return}
        manual.tap()
        let crop=app.descendants(matching:.any)["photo.crop.frame"]
        let guide=app.staticTexts["fastphoto.manualGuide"]
        guard wait("Manual guide did not resolve",app:app,{crop.value as? String=="0,0,300,510" && guide.label.contains("detected borders")}) else {return}
        let w=min(crop.frame.width-18,(crop.frame.height-18)*300/510),h=w*510/300
        let start=app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:crop.frame.midX-w/2-app.frame.minX,dy:crop.frame.midY-h/2-app.frame.minY))
        // Finish four points short of the actual border; the source guide
        // must magnetize to the exact 136px boundary, not just round pixels.
        start.press(forDuration:0.08,thenDragTo:start.withOffset(CGVector(dx:0,dy:h*136/510-4)))
        guard wait("Manual edge did not snap to actual matte",app:app,{crop.value as? String=="0,136,300,374"}) else {return}
        app.buttons["Apply crop"].tap()
        guard wait("Manual crop did not return to tools",app:app,{manual.isHittable && !crop.exists}) else {return}
        app.buttons["Undo"].tap()
        auto.tap()
        let notice=app.descendants(matching:.any)["photo.notice.text"]
        guard wait("Auto crop did not report an actual change",app:app,{notice.exists && notice.label.contains("1 changed")}) else {return}
        // Real horizontal travel (not merely an accepted swipe), then return.
        // Use the visible scroll viewport, not the oversized text's frame.
        let scroll=app.scrollViews["photo.notice.scroll"]
        guard wait("Notification scroll viewport missing",app:app,{
            scroll.isHittable && Int(notice.value as? String ?? "") != nil
        }),let initial=Int(notice.value as? String ?? "") else {return}
        let left=scroll.coordinate(withNormalizedOffset:CGVector(dx:0.2,dy:0.5))
        let right=scroll.coordinate(withNormalizedOffset:CGVector(dx:0.8,dy:0.5))
        right.press(forDuration:0.05,thenDragTo:left)
        guard wait("Notification did not actually scroll left",app:app,{
            (Int(notice.value as? String ?? "") ?? initial) >= initial+12 && manual.isHittable && auto.isHittable
        }) else {return}
        let travelled=Int(notice.value as? String ?? "") ?? initial
        left.press(forDuration:0.05,thenDragTo:right)
        guard wait("Notification did not actually scroll back",app:app,{
            (Int(notice.value as? String ?? "") ?? travelled) <= travelled-12 && manual.isHittable && auto.isHittable
        }) else {return}
        app.buttons["Dismiss notification"].tap()
        manual.tap()
        guard wait("Automatic crop is not exact",app:app,{crop.value as? String=="0,136,300,374"}) else {return}
        let portrait=crop.frame
        XCUIDevice.shared.orientation = .landscapeLeft
        guard wait("Landscape crop controls not reachable",app:app,{app.frame.width>app.frame.height && app.buttons["Apply crop"].isHittable && app.buttons["Cancel"].isHittable && crop.value as? String=="0,136,300,374" && crop.frame.width>portrait.width}) else {return}
        let screenshot=XCTAttachment(screenshot:app.screenshot());screenshot.name="Fast Photo · landscape manual crop";screenshot.lifetime = .keepAlways;add(screenshot)
        app.buttons["Cancel"].tap()
        guard wait("Landscape manual crop route did not restore tools",app:app,{manual.isHittable && auto.isHittable}) else {return}
    }
    func testNativeFastPhotoNoticePinAndExpiry() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-fastphoto-matte-ui-test","-angel.notice.autoHide","YES","-angel.notice.seconds","20","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let auto=app.buttons["fastphoto.autoCrop"]
        guard wait("Auto crop missing",app:app,timeout:100,{auto.isHittable && auto.isEnabled}) else {return}
        auto.tap()
        let pin=app.buttons["photo.notice.pin"]
        guard wait("Notification pin missing",app:app,{pin.isHittable}) else {return}
        pin.tap()
        guard wait("Notification did not pin",app:app,{pin.label.contains("Pinned")}) else {return}
        // Exceed the configured deadline with the real mounted notification,
        // never treating a timer value alone as proof that it remains visible.
        let vanished=NSPredicate { _,_ in !pin.exists }
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:vanished,object:nil)],timeout:22),.timedOut)
        XCTAssertTrue(pin.isHittable)
        pin.tap()
        guard wait("Notification did not unpin",app:app,{pin.exists && pin.label.contains("Swipe to read")}) else {return}
        guard wait("Configured notification did not hide",app:app,timeout:35,{!pin.exists && auto.isHittable}) else {return}
    }

}
