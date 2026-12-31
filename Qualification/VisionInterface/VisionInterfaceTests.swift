// SPDX-License-Identifier: MIT
import XCTest

/// Native tests for the disposable, patched Vision candidate. Copy into the
/// existing AppUITests target ONLY in that candidate, not an unmounted checkout.
final class VisionInterfaceTests: XCTestCase {
    private let firstID="timeline.clip.80000000-0000-0000-0000-000000000001"
    private func wait(_ message:String,timeout:TimeInterval=40,_ condition:@escaping ()->Bool)->Bool {
        let predicate=NSPredicate { _,_ in condition() }
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout)
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }
    private func reveal(_ element:XCUIElement,in app:XCUIApplication)->Bool {
        if element.exists && element.isHittable { return true }
        for _ in 0..<4 {
            app.swipeUp()
            if element.exists && element.isHittable { return true }
        }
        for _ in 0..<5 {
            app.swipeDown()
            if element.exists && element.isHittable { return true }
        }
        return false
    }
    private func tap(_ element:XCUIElement,in app:XCUIApplication)->Bool {
        guard reveal(element,in:app) else { XCTFail("Unreachable control: "+element.identifier);return false }
        element.tap()
        return true
    }
    private func capture(_ name:String) {
        let a=XCTAttachment(screenshot:XCUIScreen.main.screenshot())
        a.name=name;a.lifetime = .keepAlways;add(a)
    }
    private func sourceTick(_ element:XCUIElement)->Double? {
        guard let value=element.value as? String,let first=value.split(separator:" ").first else{return nil}
        return Double(first)
    }
    private func ready(_ app:XCUIApplication)->Bool {
        let fullscreen=app.buttons["preview.fullscreen"]
        return wait("Real editor fixture missing",timeout:100,{
            fullscreen.exists && fullscreen.value as? String == "gesture-fixture"
        })
    }
    private func setMode(_ title:String,app:XCUIApplication)->Bool {
        let settings=app.buttons["Settings"]
        if !reveal(settings,in:app) {
            // Vision header is horizontal in compact width.
            let rail=app.coordinate(withNormalizedOffset:CGVector(dx:0.80,dy:0.10))
            rail.press(forDuration:0.05,thenDragTo:app.coordinate(withNormalizedOffset:CGVector(dx:0.15,dy:0.10)))
        }
        guard tap(settings,in:app) else{return false}
        let picker=app.segmentedControls["settings.workspaceInterface"]
        let option=picker.buttons[title]
        guard wait("Mode picker missing", { picker.exists && option.exists && option.isEnabled }) else{return false}
        option.tap()
        guard tap(app.buttons["Done"],in:app) else{return false}
        return true
    }

    func testNativeVisionSwitchPreservesTrimUndoAndOG() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-vision-ui-reset","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard ready(app) else{return}
        let first=app.buttons[firstID]
        guard reveal(first,in:app) else{XCTFail("First clip missing");return}
        let trailing=app.descendants(matching:.any)["timeline.trim.trailing"]
        guard reveal(trailing,in:app),let baseline=sourceTick(trailing) else{XCTFail("Missing trailing source time");return}
        let from=trailing.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        from.press(forDuration:0.05,thenDragTo:from.withOffset(CGVector(dx:-24,dy:0)))
        guard wait("Native trim did not shorten clip", { (self.sourceTick(trailing) ?? baseline) < baseline-0.001 }) else{return}
        guard let edited=sourceTick(trailing) else{XCTFail("Edited source time absent");return}
        let editedLabel=first.label
        guard setMode("Vision",app:app) else{return}
        let command=app.buttons["vision.command.Split"]
        guard wait("Vision not mounted", { command.exists }) else{return}
        guard reveal(first,in:app),reveal(trailing,in:app) else{XCTFail("Lost timeline on mode change");return}
        XCTAssertEqual(first.label,editedLabel)
        XCTAssertEqual(sourceTick(trailing) ?? -1,edited,accuracy:0.001)
        capture("Vision_Edit_AfterModeSwitch")
        guard tap(app.buttons["workspace.undo"],in:app) else{return}
        guard wait("Undo history was lost", { abs((self.sourceTick(trailing) ?? -1)-baseline)<0.001 }) else{return}
        guard setMode("OG",app:app) else{return}
        guard wait("OG not restored", { !command.exists }) else{return}
        guard reveal(trailing,in:app) else{XCTFail("OG lost timeline");return}
        XCTAssertEqual(sourceTick(trailing) ?? -1,baseline,accuracy:0.001)
        capture("OG_Edit_Restored")
        guard setMode("Vision",app:app) else{return}
        guard wait("Vision not mounted before relaunch", { command.exists }) else{return}
        app.terminate()
        app.launchArguments=["--angel-gesture-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard ready(app) else{return}
        XCTAssertTrue(wait("Persisted mode did not reopen Vision") { command.exists })
    }

    func testNativeVisionSequenceSwitchKeepsIndependentUndo() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-sequence-demo","--angel-vision-ui-reset",
                             "-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard ready(app) else{return}
        let original=app.buttons["sequence.00000000-0000-0000-0000-000000000001"]
        let alternative=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label CONTAINS %@", "sequence.", "Alternative cut")).firstMatch
        guard wait("Two real sequence buttons absent",timeout:100,{ original.exists && alternative.exists }) else{return}
        guard tap(original,in:app),wait("Original sequence not selected", { original.isSelected }) else{return}
        let originalClip=app.buttons[firstID]
        guard tap(originalClip,in:app) else{return}
        let originalLabel=originalClip.label
        let trailing=app.descendants(matching:.any)["timeline.trim.trailing"]
        guard reveal(trailing,in:app),let originalEnd=sourceTick(trailing) else{XCTFail("Original source interval absent");return}
        guard tap(alternative,in:app),wait("Alternative sequence not selected", { alternative.isSelected && !originalClip.exists }) else{return}
        // A duplicate sequence deliberately remaps all clip IDs, sharing the
        // asset. Select a real clip from that sequence, not a guessed UUID.
        let alternateClip=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "timeline.clip.")).firstMatch
        guard tap(alternateClip,in:app) else{return}
        let alternateID=alternateClip.identifier
        guard !alternateID.isEmpty,alternateID != firstID,
              reveal(trailing,in:app),let initialEnd=sourceTick(trailing) else{XCTFail("Alternative source interval absent");return}
        let from=trailing.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        from.press(forDuration:0.05,thenDragTo:from.withOffset(CGVector(dx:-24,dy:0)))
        guard wait("Alternative trim did not commit", { (self.sourceTick(trailing) ?? initialEnd)<initialEnd-0.001 }),
              let editedEnd=sourceTick(trailing) else{return}
        guard setMode("Vision",app:app),
              wait("Vision lost the alternative sequence", { alternative.exists && alternative.isSelected }) else{return}
        let retained=app.buttons[alternateID]
        guard reveal(retained,in:app),reveal(trailing,in:app) else{XCTFail("Alternative edited clip not retained");return}
        XCTAssertEqual(sourceTick(trailing) ?? -1,editedEnd,accuracy:0.001)
        guard tap(app.buttons["workspace.undo"],in:app),
              wait("Alternative Undo did not restore exact source end", {
                  alternative.isSelected && abs((self.sourceTick(trailing) ?? -1)-initialEnd)<0.001
              }) else{return}
        capture("Vision_AlternativeSequence_Undo")
        guard setMode("OG",app:app),
              wait("OG lost active sequence", { alternative.exists && alternative.isSelected }),
              tap(original,in:app),wait("Original sequence not restored", { original.isSelected }) else{return}
        guard tap(originalClip,in:app),reveal(trailing,in:app) else{return}
        XCTAssertEqual(originalClip.label,originalLabel)
        XCTAssertEqual(sourceTick(trailing) ?? -1,originalEnd,accuracy:0.001)
        capture("OG_OriginalSequence_Unchanged")
    }

    func testNativeVisionSixSurfaceCaptures() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-vision-ui-start","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard ready(app),wait("Vision Edit missing", { app.buttons["vision.command.Split"].exists }) else{return}
        capture("Vision_01_Edit")
        guard tap(app.buttons["vision.command.Speed"],in:app),
              wait("Actual Velocity graph missing", { app.descendants(matching:.any)["vision.velocity.graph"].exists }) else{return}
        capture("Vision_06_Velocity")
        guard tap(app.buttons["vision.command.Cancel"],in:app) else{return}
        guard tap(app.buttons["vision.inspector.color"],in:app),
              tap(app.buttons["vision.inspector.open.color"],in:app),
              wait("Actual grading samples not decoded",timeout:100,{
                  app.sliders["Before and after comparison"].exists
              }) else{return}
        capture("Vision_05_Color")
        guard tap(app.buttons["Cancel"],in:app) else{return}
        guard tap(app.buttons["vision.inspector.transform"],in:app),
              tap(app.buttons["vision.inspector.crop"],in:app),
              wait("Actual manual crop sample not decoded",timeout:100,{
                  app.descendants(matching:.any)["vision.reframe.decodedSample"].exists
              }) else{return}
        let cropSample=app.descendants(matching:.any)["vision.reframe.decodedSample"]
        guard wait("Manual crop must use the authored landscape canvas",{
            app.staticTexts["Proposed canvas 320 × 180"].exists
        }) else{return}
        XCTAssertGreaterThan(cropSample.frame.width,0)
        XCTAssertGreaterThan(cropSample.frame.height,0)
        XCTAssertEqual(cropSample.frame.width/cropSample.frame.height,320.0/180.0,accuracy:0.1)
        capture("Vision_03_ManualFraming")
        guard tap(app.buttons["Cancel"],in:app) else{return}
        XCUIDevice.shared.orientation = .portrait
        let projects=app.buttons["Projects"]
        guard tap(projects,in:app),wait("Actual library missing", { app.buttons["New project"].exists }) else{return}
        capture("Vision_02_Library")
        app.terminate()
        app.launchArguments=["--angel-gesture-ui-test","--angel-vision-ui-start","--angel-vision-caption-fixture",
                             "-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard wait("Authored cue fixture not mounted",timeout:100,{
            app.staticTexts["Source cue timing"].exists &&
            app.textViews.containing(NSPredicate(format:"value CONTAINS %@", "Authored fixture cue")).firstMatch.exists
        }) else{return}
        capture("Vision_04_Captions_AuthoredFixture")
        // Commit through the same review transaction as recognized cues. A
        // review-only draft alone cannot prove editor caption control parity.
        guard tap(app.navigationBars["Review captions"].buttons["Apply"],in:app) else{return}
        let preview=app.switches["Preview captions"]
        guard wait("Committed cues did not expose preview controls",timeout:100,{ preview.exists }) else{return}
        guard tap(preview,in:app),wait("Caption preview did not toggle off",{ preview.value as? String == "0" }),
              tap(preview,in:app),wait("Caption preview did not toggle on",{ preview.value as? String == "1" }) else{return}
        let style=app.buttons["Caption style"]
        guard tap(style,in:app),tap(app.buttons["Bold"],in:app),
              wait("Caption style not applied",{ style.value as? String == "Bold" }) else{return}
        let canvas=app.buttons["Canvas size"]
        guard reveal(canvas,in:app) else{XCTFail("Canvas menu missing in Vision");return}
        XCTAssertEqual(canvas.value as? String,"320 × 180")
        guard tap(canvas,in:app),tap(app.buttons["Portrait 9:16"],in:app),
              tap(app.buttons["720 × 1280"],in:app),
              wait("Actual portrait canvas not committed",timeout:100,{ canvas.value as? String == "720 × 1280" }) else{return}
        guard tap(app.buttons["Export SRT"],in:app),
              wait("Subtitle file was not prepared",timeout:100,{ app.buttons["Share SRT"].exists }) else{return}
        capture("Vision_CommittedCaptions_Portrait_SRT")
        guard setMode("OG",app:app),wait("OG lost committed canvas and captions",{
            canvas.value as? String == "720 × 1280" && style.value as? String == "Bold" && preview.value as? String == "1" &&
            app.buttons["Share SRT"].exists
        }) else{return}
    }
}
