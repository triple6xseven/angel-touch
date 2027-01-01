import XCTest

/// A mounted-control witness: the saved recipe readout, not the ruler's
/// drawing or an internal callback, must move and undo after a real drag.
final class PhotoAdjustmentGestureTests: XCTestCase {
    private func wait(_ message: String, timeout: TimeInterval = 30,
                      _ predicate: @escaping () -> Bool) -> Bool {
        let condition = NSPredicate { _, _ in predicate() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: nil)], timeout: timeout)
        XCTAssertEqual(result, .completed, message)
        return result == .completed
    }
    private func value(_ element: XCUIElement) -> Double? {
        (element.value as? String).flatMap(Double.init)
    }
    private func select(_ tool: String, app: XCUIApplication) -> Bool {
        let identifier = "photo.tool." + tool
        let button = app.buttons[identifier]
        let rail = app.scrollViews.containing(.button, identifier: identifier).firstMatch
        for _ in 0..<4 where !button.isHittable { rail.swipeLeft() }
        guard wait("Tool unavailable: " + tool, { button.exists && button.isHittable }) else { return false }
        button.tap()
        return wait("Tool not selected: " + tool, { button.isSelected })
    }
    func testNativeAdjustmentDragAcrossThemes() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        for glass in [false, true] {
            for precision in [false, true] {
                let app = XCUIApplication()
                app.launchArguments = ["--angel-slider-ui-test",
                    glass ? "--angel-glass-demo" : "--angel-slider-classic",
                    precision ? "--angel-precision-rulers" : "--angel-slider-legacy",
                    "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
                app.launch()
                let readout = app.buttons["photo.adjustment.value.Exposure"]
                let control = app.descendants(matching: .any)[precision ? "adjustment.ruler.Exposure" : "photo.adjustment.Exposure"]
                let undo = app.buttons["photo.undo"], redo = app.buttons["photo.redo"]
                let expectedTheme = glass ? "angelGlass" : "classic"
                guard wait("Adjustment fixture/control not mounted in \(expectedTheme), precision=\(precision)", timeout: 100, {
                    control.exists && control.isHittable && control.isEnabled && readout.isEnabled && self.value(readout) == 0 &&
                    undo.exists && undo.value as? String == expectedTheme
                }) else {
                    let hierarchy = XCTAttachment(string: app.debugDescription)
                    hierarchy.name = "Adjustment accessibility hierarchy"
                    hierarchy.lifetime = .keepAlways; add(hierarchy)
                    return
                }
                let start = control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let move = control.frame.width * (precision ? -0.28 : 0.28)
                start.press(forDuration: 0.08, thenDragTo: start.withOffset(CGVector(dx: move, dy: 0)))
                // Keep one real drag; never substitute a tap or repeat the
                // edit. Build 280's recording showed the value move, while
                // the AX host failed to report idle and the readout query
                // timed out. Await the actual readout, not host idleness.
                let mode = "glass=\(glass) precision=\(precision)"
                let changedCondition = NSPredicate { _, _ in
                    readout.exists && (self.value(readout) ?? 0) > 0.20
                }
                let changedResult = XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                    predicate: changedCondition, object: nil)], timeout: 100)
                if changedResult != .completed {
                    let evidence = XCTAttachment(screenshot: app.screenshot())
                    evidence.name = "Failed adjustment · " + mode
                    evidence.lifetime = .keepAlways; add(evidence)
                    let finalValue = readout.exists ? String(describing: readout.value) : "missing"
                    XCTFail("Actual drag did not change exposure (" + mode + "), final readout: " + finalValue)
                    return
                }
                guard let changed = value(readout) else { XCTFail("Missing final exposure"); return }
                guard wait("Undo unavailable after drag", { undo.exists && undo.isHittable && undo.isEnabled }) else { return }
                undo.tap()
                guard wait("One Undo did not restore original exposure", { self.value(readout) == 0 }) else { return }
                redo.tap()
                guard wait("Redo did not restore exact exposure", { self.value(readout) == changed }) else { return }
                let evidence = XCTAttachment(screenshot: app.screenshot())
                evidence.name = "Adjustment · glass=\(glass) precision=\(precision)"
                evidence.lifetime = .keepAlways; add(evidence)
                app.terminate()
            }
        }
    }

    func testNativeCropCornerAndUndo() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["--angel-photo-switch-ui-test","--angel-slider-classic","--angel-slider-legacy","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let stage = app.descendants(matching: .any)["photo.preview.stage"]
        guard wait("Photo fixture not mounted", timeout:100,{stage.exists && stage.frame.height>100}),select("crop",app:app) else{return}
        let crop=app.descendants(matching:.any)["photo.crop.frame"]
        guard wait("Editable crop surface missing",{crop.exists && crop.isHittable && crop.value as? String=="0,0,128,101"}) else{return}
        // Same 18-point viewport inset and 128×101 fixture as PhotoCropFrameCanvas.
        let w=min(crop.frame.width-18,(crop.frame.height-18)*128/101)
        let h=w*101/128
        let start=app.coordinate(withNormalizedOffset:.zero).withOffset(CGVector(dx:crop.frame.midX-w/2-app.frame.minX,dy:crop.frame.midY-h/2-app.frame.minY))
        start.press(forDuration:0.08,thenDragTo:start.withOffset(CGVector(dx:22,dy:22)))
        guard wait("Actual crop corner did not resize",{(crop.value as? String) != "0,0,128,101" && self.appCropValid(crop)}) else{return}
        let undo=app.buttons["photo.undo"]
        guard wait("Undo not available",{undo.exists && undo.isEnabled && undo.isHittable}) else{return}
        undo.tap()
        guard wait("Crop gesture did not undo as one edit",{crop.value as? String=="0,0,128,101"}) else{return}
    }
    func testNativePhotoRotationKeepsControls() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-photo-switch-ui-test","--angel-glass-demo","--angel-slider-legacy","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let stage=app.descendants(matching:.any)["photo.preview.stage"]
        guard wait("Photo fixture not mounted",timeout:100,{stage.exists && stage.frame.height>100}),select("crop",app:app) else{return}
        let rotate=app.buttons["photo.crop.rotate"], flip=app.buttons["photo.crop.flip"], reset=app.buttons["photo.crop.reset"]
        let zoom=app.buttons["photo.adjustment.value.Zoom"]
        let crop=app.descendants(matching:.any)["photo.crop.frame"]
        guard wait("Crop actions are not all reachable before rotation",{rotate.isHittable && flip.isHittable && reset.isHittable && zoom.isHittable && crop.value as? String=="0,0,128,101"}) else{return}
        let before=stage.frame,actions=rotate.frame
        rotate.tap()
        guard wait("Rotation shrank stage or hid controls",{
            crop.value as? String=="0,0,101,128" &&
            abs(stage.frame.height-before.height)<1 && abs(rotate.frame.minY-actions.minY)<1 &&
            rotate.isHittable && flip.isHittable && reset.isHittable && zoom.isHittable
        }) else{return}
        let undo=app.buttons["photo.undo"];undo.tap()
        XCTAssertTrue(wait("Undo did not restore the original crop",{crop.value as? String=="0,0,128,101" && abs(stage.frame.height-before.height)<1}))
    }

    private func inspectionValue(_ view:XCUIElement)->[Double]? {
        guard let value=view.value as? String else{return nil}
        let parts=value.split(separator:";").compactMap{Double($0)}
        return parts.count==3 ? parts : nil
    }

    func testNativePhotoPinchIsInspectionNotEditing() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        defer {XCUIDevice.shared.orientation = .portrait}
        let app=XCUIApplication()
        app.launchArguments=["--angel-photo-switch-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let preview=app.descendants(matching:.any)["photo.preview.inspection"]
        guard wait("Plain preview is not mounted",timeout:100,{preview.isHittable && self.inspectionValue(preview)?.first==1}),
              select("looks",app:app) else{return}
        let undo=app.buttons["photo.undo"]
        XCTAssertFalse(undo.isEnabled)
        preview.pinch(withScale:2,velocity:1)
        guard wait("Photo pinch did not enlarge",{(self.inspectionValue(preview)?.first ?? 1)>1.25}),
              let before=inspectionValue(preview) else{return}
        let start=preview.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        start.press(forDuration:0.08,thenDragTo:start.withOffset(CGVector(dx:35,dy:0)))
        guard wait("Photo inspection pan did not move focus",{
            guard let current=self.inspectionValue(preview) else{return false}
            return abs(current[1]-before[1])>0.01
        }),let saved=inspectionValue(preview) else{return}
        XCUIDevice.shared.orientation = .landscapeRight
        guard wait("Landscape inspection lost the stored focus",{preview.frame.width>preview.frame.height && self.inspectionValue(preview)==saved}) else{return}
        XCUIDevice.shared.orientation = .portrait
        guard wait("Returning portrait lost the stored focus",{preview.frame.height>100 && self.inspectionValue(preview)==saved}),
              select("cutout",app:app) else{return}
        let erase=app.buttons["Erase"]
        guard wait("Erase control unavailable",{erase.isHittable}) else{return}
        erase.tap()
        let prior=self.inspectionValue(preview)?.first ?? 1
        preview.pinch(withScale:1.4,velocity:1)
        guard wait("Pinch while Erase active failed",{(self.inspectionValue(preview)?.first ?? 1)>prior+0.1}) else{return}
        XCTAssertFalse(undo.isEnabled,"Inspection created an edit or mask stroke")
        guard select("retouch",app:app) else{return}
        let retouch=app.descendants(matching:.any)["photo.retouch.inspection"]
        guard wait("Retouch image missing",{retouch.isHittable && self.inspectionValue(retouch)?.first==1}) else{return}
        retouch.pinch(withScale:2,velocity:1)
        XCTAssertTrue(wait("Retouch pinch not applied",{(self.inspectionValue(retouch)?.first ?? 1)>1.25}))
        XCTAssertFalse(undo.isEnabled,"Retouch navigation created a repair")
    }

    func testNativeExportStaysStableAndOpensOnFirstTapDuringPreview() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-export-stability-ui-test","--angel-slider-classic","--angel-slider-legacy","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let header=app.buttons["photo.export.header"]
        let slider=app.descendants(matching:.any)["photo.adjustment.Exposure"]
        let readout=app.buttons["photo.adjustment.value.Exposure"]
        guard wait("Export stability fixture missing",timeout:100,{header.isHittable && header.isEnabled && slider.isHittable && self.value(readout)==0}) else{return}
        let frame=header.frame
        let point=slider.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        point.press(forDuration:0.08,thenDragTo:point.withOffset(CGVector(dx:slider.frame.width*0.25,dy:0)))
        guard wait("Preview never entered the held rendering state",{header.value as? String=="preparing-preview" && (self.value(readout) ?? 0)>0.1 && header.isEnabled}) else{return}
        XCTAssertEqual(header.frame.minX,frame.minX,accuracy:1)
        XCTAssertEqual(header.frame.minY,frame.minY,accuracy:1)
        XCTAssertEqual(header.frame.width,frame.width,accuracy:1)
        XCTAssertEqual(header.frame.height,frame.height,accuracy:1)
        header.tap()
        XCTAssertTrue(wait("One Export tap did not open the actual result menu",timeout:60,{
            app.navigationBars["Export photo"].exists && app.buttons["Share or save to Files"].exists
        }))
    }

    private func appCropValid(_ crop: XCUIElement) -> Bool {
        guard let text=crop.value as? String else{return false}
        let numbers=text.split(separator:",").compactMap{Int($0)}
        return numbers.count==4 && numbers[0]>0 && numbers[1]>0 &&
            numbers[0]+numbers[2]==128 && numbers[1]+numbers[3]==101
    }
}
