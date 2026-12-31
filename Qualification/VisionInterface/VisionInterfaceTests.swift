// SPDX-License-Identifier: MIT
import XCTest
import UIKit
import CryptoKit

/// Native tests for the disposable, patched Vision candidate. Copy into the
/// existing AppUITests target ONLY in that candidate, not an unmounted checkout.
final class VisionInterfaceTests: XCTestCase {
    private let firstID="timeline.clip.80000000-0000-0000-0000-000000000001"
    private let surfaces:[String:Bool]=[
        "Vision_01_Edit":true,"Vision_02_Library":false,"Vision_03_ManualFraming":true,
        "Vision_04_Captions_AuthoredFixture":false,"Vision_05_Color":true,"Vision_06_Velocity":true
    ] // true = landscape
    private var surfaceHashes:[String:Data]=[:]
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
        let strip=app.scrollViews["vision.command.strip"]
        if strip.exists {
                for _ in 0..<4 {
                    strip.swipeLeft()
                    if element.exists && element.isHittable { return true }
                }
                for _ in 0..<4 {
                    strip.swipeRight()
                    if element.exists && element.isHittable { return true }
                }
        }
        return false
    }
    private func tap(_ element:XCUIElement,in app:XCUIApplication)->Bool {
        guard reveal(element,in:app) else { XCTFail("Unreachable control: "+element.debugDescription);return false }
        element.tap()
        return true
    }
    private func capture(_ name:String) {
        let screenshot=XCUIScreen.main.screenshot()
        if let landscape=surfaces[name] {
            let bytes=screenshot.pngRepresentation
            guard let image=UIImage(data:bytes),let pixels=image.cgImage,pixels.width>0,pixels.height>0 else {
                XCTFail("Invalid native PNG: "+name);return
            }
            XCTAssertEqual(pixels.width>pixels.height,landscape,"Unexpected native screenshot orientation: "+name)
            XCTAssertNotEqual(pixels.width,pixels.height)
            let hash=Data(SHA256.hash(data:bytes))
            XCTAssertNil(surfaceHashes[name],"Duplicate required capture name")
            XCTAssertFalse(surfaceHashes.values.contains(hash),"Duplicate native screenshot bytes")
            surfaceHashes[name]=hash
        }
        let a=XCTAttachment(screenshot:screenshot)
        a.name=name;a.lifetime = .keepAlways;add(a)
    }
    private func timelineEdgeTick(_ element:XCUIElement)->Int64? {
        guard let value=element.value as? String,let first=value.split(separator:" ").first,
              let seconds=Double(first),seconds.isFinite,seconds>=0,
              let tick=Int64(exactly:(seconds*600).rounded()) else{return nil}
        return tick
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
        guard reveal(trailing,in:app),let baseline=timelineEdgeTick(trailing) else{XCTFail("Missing trailing timeline edge");return}
        let from=trailing.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        from.press(forDuration:0.05,thenDragTo:from.withOffset(CGVector(dx:-24,dy:0)))
        guard wait("Native trim did not shorten clip", { (self.timelineEdgeTick(trailing) ?? baseline) < baseline }) else{return}
        guard let edited=timelineEdgeTick(trailing) else{XCTFail("Edited timeline edge absent");return}
        let editedLabel=first.label
        guard setMode("Vision",app:app) else{return}
        let command=app.buttons["vision.command.Split"]
        guard wait("Vision not mounted", { command.exists }) else{return}
        guard reveal(first,in:app),reveal(trailing,in:app) else{XCTFail("Lost timeline on mode change");return}
        XCTAssertEqual(first.label,editedLabel)
        XCTAssertEqual(timelineEdgeTick(trailing),edited)
        capture("Vision_Edit_AfterModeSwitch")
        guard tap(app.buttons["workspace.undo"],in:app) else{return}
        guard wait("Undo history was lost", { self.timelineEdgeTick(trailing)==baseline }) else{return}
        guard setMode("OG",app:app) else{return}
        guard wait("OG not restored", { !command.exists }) else{return}
        guard reveal(trailing,in:app) else{XCTFail("OG lost timeline");return}
        XCTAssertEqual(timelineEdgeTick(trailing),baseline)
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
        let original=app.buttons["sequence.00000000-0000-0000-0000-000000000001"]
        let alternative=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label CONTAINS %@", "sequence.", "Alternative cut")).firstMatch
        guard wait("Two real sequence buttons absent",timeout:100,{ original.exists && alternative.exists }) else{return}
        guard tap(original,in:app),wait("Original sequence not selected", { original.isSelected }),ready(app) else{return}
        let originalClip=app.buttons[firstID]
        guard tap(originalClip,in:app) else{return}
        let originalLabel=originalClip.label
        let trailing=app.descendants(matching:.any)["timeline.trim.trailing"]
        guard reveal(trailing,in:app),let originalEnd=timelineEdgeTick(trailing) else{XCTFail("Original timeline edge absent");return}
        guard tap(alternative,in:app),wait("Alternative sequence not selected", { alternative.isSelected && !originalClip.exists }) else{return}
        // A duplicate sequence deliberately remaps all clip IDs, sharing the
        // asset. Select a real clip from that sequence, not a guessed UUID.
        let alternateClip=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@", "timeline.clip.")).firstMatch
        guard tap(alternateClip,in:app) else{return}
        let alternateID=alternateClip.identifier
        guard !alternateID.isEmpty,alternateID != firstID,
              reveal(trailing,in:app),let initialEnd=timelineEdgeTick(trailing) else{XCTFail("Alternative timeline edge absent");return}
        let from=trailing.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        from.press(forDuration:0.05,thenDragTo:from.withOffset(CGVector(dx:-24,dy:0)))
        guard wait("Alternative trim did not commit", { (self.timelineEdgeTick(trailing) ?? initialEnd)<initialEnd }) else{return}
        guard let editedEnd=timelineEdgeTick(trailing) else{XCTFail("Alternative edited edge absent");return}
        guard setMode("Vision",app:app),
              wait("Vision lost the alternative sequence", { alternative.exists && alternative.isSelected }) else{return}
        let retained=app.buttons[alternateID]
        guard reveal(retained,in:app),reveal(trailing,in:app) else{XCTFail("Alternative edited clip not retained");return}
        XCTAssertEqual(timelineEdgeTick(trailing),editedEnd)
        guard tap(app.buttons["workspace.undo"],in:app),
              wait("Alternative Undo did not restore exact timeline edge", {
                  alternative.isSelected && self.timelineEdgeTick(trailing)==initialEnd
              }) else{return}
        capture("Vision_AlternativeSequence_Undo")
        guard setMode("OG",app:app),
              wait("OG lost active sequence", { alternative.exists && alternative.isSelected }),
              tap(original,in:app),wait("Original sequence not restored", { original.isSelected }) else{return}
        guard tap(originalClip,in:app),reveal(trailing,in:app) else{XCTFail("Original edge missing after Undo");return}
        XCTAssertEqual(originalClip.label,originalLabel)
        XCTAssertEqual(timelineEdgeTick(trailing),originalEnd)
        capture("OG_OriginalSequence_Unchanged")
    }

    func testNativeVisionSixSurfaceCaptures() {
        continueAfterFailure=false
        surfaceHashes.removeAll()
        defer { XCTAssertEqual(Set(surfaceHashes.keys),Set(surfaces.keys),"Missing required native surfaces") }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-vision-ui-start","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        guard ready(app),wait("Vision Edit missing", { app.buttons["vision.command.Split"].exists }) else{return}
        capture("Vision_01_Edit")
        let trailing=app.descendants(matching:.any)["timeline.trim.trailing"]
        guard reveal(trailing,in:app),let baseline=timelineEdgeTick(trailing) else {
            XCTFail("Missing initial editor edge for Velocity witness");return
        }
        XCTAssertEqual(baseline,1200)
        guard tap(app.buttons["vision.command.Speed"],in:app),
              wait("Actual Velocity graph missing", { app.descendants(matching:.any)["vision.velocity.graph"].exists }) else{return}
        capture("Vision_06_Velocity")
        guard tap(app.buttons["Section playback rate"],in:app),
              tap(app.buttons["2.00×"],in:app),
              wait("Edited rate did not project output cursor",{ let value=app.staticTexts["vision.velocity.outputCursor"]; return value.exists && value.label.contains("150 ticks") }),
              tap(app.buttons["vision.command.Apply"],in:app),
              wait("Velocity did not commit exact shortened timeline edge",timeout:100,{ self.timelineEdgeTick(trailing)==900 }) else{return}
        guard tap(app.buttons["workspace.undo"],in:app),
              wait("Velocity Undo did not restore exact original edge",timeout:100,{ self.timelineEdgeTick(trailing)==baseline }) else{return}
        guard tap(app.buttons["vision.inspector.color"],in:app),
              tap(app.buttons["vision.inspector.open.color"],in:app),
              wait("Actual grading samples not decoded",timeout:100,{
                  app.sliders["Before and after comparison"].exists
              }) else{return}
        guard tap(app.segmentedControls["vision.color.scopeMode"].buttons["RGB"],in:app),
              wait("Measured RGB scope missing",{ app.descendants(matching:.any)["vision.color.rgbHistogram"].exists }) else{return}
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
        guard tap(app.buttons["Next cue"],in:app) else{return}
        let editor=app.textViews.containing(NSPredicate(format:"value CONTAINS %@", "Authored fixture cue")).firstMatch
        guard tap(editor,in:app) else{return}
        editor.typeText(" updated")
        let ruler=app.descendants(matching:.any)["vision.caption.ruler"]
        guard wait("Ruler did not reflect the corrected draft text", {
            (ruler.value as? String)?.contains("updated")==true
        }) else{return}
        capture("Vision_Captions_CorrectedDraft")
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
