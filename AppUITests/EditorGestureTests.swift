import XCTest

/// Native XCUITest sends real touch gestures to the mounted editor on the
/// disposable CI simulator. Model-level fixtures remain separate.
final class EditorGestureTests: XCTestCase {
    private let firstID = "timeline.clip.80000000-0000-0000-0000-000000000001"
    private let thirdID = "timeline.clip.80000000-0000-0000-0000-000000000003"

    private func wait(_ message: String, timeout: TimeInterval = 30,
                      _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout)
        XCTAssertEqual(result, .completed, message)
        return result == .completed
    }

    private func reveal(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
        for _ in 0..<4 {
            if element.exists && element.isHittable { return true }
            app.swipeUp()
        }
        return element.exists && element.isHittable
    }

    private func readZoom(_ element: XCUIElement) -> [Double]? {
        guard let value = element.value as? String else { return nil }
        let values = value.split(separator: ";").compactMap { Double($0) }
        return values.count == 3 ? values : nil
    }

    private func readTick(_ element: XCUIElement) -> Double? {
        guard let value = element.value as? String, let first = value.split(separator: " ").first else { return nil }
        return Double(first)
    }

    func testNativePinchTrimMoveAndUndo() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--angel-gesture-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()

        let fullscreen = app.buttons["preview.fullscreen"]
        guard wait("Real editor and video fixture did not appear", timeout: 100, { fullscreen.exists && fullscreen.isHittable && fullscreen.value as? String == "gesture-fixture" }) else { return }
        fullscreen.tap()
        let close = app.buttons["preview.fullscreen.close"]
        guard wait("Full-screen close control not independently addressable", { close.exists && close.isHittable }) else {
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "Full-screen accessibility hierarchy"
            hierarchy.lifetime = .keepAlways; add(hierarchy)
            return
        }

        let preview = app.descendants(matching: .any)["preview.zoom.surface"]
        guard wait("Zoomable native surface missing", { preview.exists && preview.isHittable && self.readZoom(preview)?.first == 1 }) else { return }
        preview.pinch(withScale: 2, velocity: 1)
        guard wait("Two-finger pinch never changed the mounted viewport", { (self.readZoom(preview)?.first ?? 1) > 1.25 }) else { return }
        guard let beforePan = readZoom(preview) else { XCTFail("Missing mounted zoom state"); return }
        // From the visible center, move horizontally where a landscape
        // source has spare content at 2x. Keep the gesture away from toolbar.
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.08, thenDragTo: preview.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.5)))
        guard wait("Zoomed view did not pan", {
            guard let changed = self.readZoom(preview) else { return false }
            return abs(changed[1] - beforePan[1]) > 0.01 && abs(changed[0] - beforePan[0]) < 0.02
        }) else { return }
        // A temporary portrait fit centers the unavailable vertical axis.
        // Rotating back must restore the actual inspected point, not just scale.
        XCUIDevice.shared.orientation = .landscapeRight
        guard wait("Full-screen preview did not rotate to landscape", {
            preview.exists && preview.frame.width > preview.frame.height && self.readZoom(preview) != nil
        }) else { return }
        guard let landscapeBefore = readZoom(preview) else { XCTFail("Missing landscape zoom state"); return }
        preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.49))
            .press(forDuration: 0.08, thenDragTo: preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.67)))
        guard wait("Landscape preview did not pan vertically", {
            guard let changed = self.readZoom(preview) else { return false }
            return abs(changed[2] - landscapeBefore[2]) > 0.03 &&
                abs(changed[0] - landscapeBefore[0]) < 0.02
        }) else { return }
        guard let inspected = readZoom(preview) else { XCTFail("Missing inspected focus"); return }
        XCUIDevice.shared.orientation = .portrait
        guard wait("Portrait preview did not temporarily center the fitting axis", {
            guard preview.exists, preview.frame.height > preview.frame.width,
                  let shown = self.readZoom(preview) else { return false }
            return abs(shown[2] - 0.5) < 0.005 &&
                abs(shown[0] - inspected[0]) < 0.02
        }) else { return }
        XCUIDevice.shared.orientation = .landscapeRight
        guard wait("Rotation lost the inspected source point", {
            guard preview.exists, preview.frame.width > preview.frame.height,
                  let shown = self.readZoom(preview) else { return false }
            return abs(shown[2] - inspected[2]) < 0.005 &&
                abs(shown[0] - inspected[0]) < 0.02
        }) else { return }
        let rotation = XCTAttachment(screenshot: app.screenshot())
        rotation.name = "Restored landscape focus"
        rotation.lifetime = .keepAlways; add(rotation)
        XCUIDevice.shared.orientation = .portrait
        guard wait("Full-screen preview did not return to portrait", {
            preview.exists && preview.frame.height > preview.frame.width
        }) else { return }

        app.buttons["preview.fullscreen.reset"].tap()
        guard wait("Reset did not restore zoom", { self.readZoom(preview)?.first == 1 }) else { return }
        close.tap()
        guard wait("Full-screen close did not return to editor", { !close.exists && fullscreen.exists }) else { return }

        let first = app.buttons[firstID]
        guard reveal(first, in: app) else { XCTFail("First clip not reachable by scrolling"); return }
        let edge = app.descendants(matching: .any)["timeline.trim.trailing"]
        guard reveal(edge, in: app), let initialEnd = readTick(edge) else {
            XCTFail("Visible trailing handle has no source time"); return
        }
        // The handle is either on the selected block or the narrow-clip rail.
        // Drag left far enough to pass one tick, never rely on a model call.
        let start = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: -24, dy: 0)))
        guard wait("Direct edge drag did not commit a shorter clip", {
            guard let end = self.readTick(edge) else { return false }
            return end < initialEnd - 0.001
        }) else { return }

        let undo = app.buttons["workspace.undo"]
        guard reveal(undo, in: app) else { XCTFail("Undo not visible"); return }
        undo.tap()
        guard wait("Undo did not restore exact trailing source position", {
            guard let end = self.readTick(edge) else { return false }
            return abs(end - initialEnd) < 0.001
        }) else { return }

        // Fit and reveal both lanes on the disposable portrait timeline.
        let otherLane = app.buttons[thirdID]
        if !otherLane.isHittable { app.swipeUp() }
        guard first.exists, first.isHittable, otherLane.exists, otherLane.isHittable else {
            XCTFail("Both lane targets must be mounted simultaneously"); return
        }
        let oldLabel = first.label
        let from = first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        // A hold alone must not create history or move the clip before
        // the subsequent real drag.
        from.press(forDuration: 0.4)
        guard wait("Stationary hold changed the timeline", {
            first.label == oldLabel && !undo.isEnabled
        }) else { return }
        let dx = first.frame.width * 1.5
        let target = from.withOffset(CGVector(dx: dx, dy: otherLane.frame.midY - first.frame.midY))
        from.press(forDuration: 0.4, thenDragTo: target)
        guard wait("Hold-and-drag did not move the clip into the other lane", {
            first.exists && first.label.contains("track 2") && first.label != oldLabel
        }) else { return }
        undo.tap()
        guard wait("Undo did not restore the original lane and time", { first.label == oldLabel }) else { return }
    }
    /// Paired control: a mostly vertical thumb swipe over the ordinary
    /// clip must scroll the real landscape inspector before we challenge
    /// the identical gesture on its inline trim edge. No model edit is
    /// permitted, and a deliberate horizontal trim must still work.
    func testNativeVerticalSwipeOnTrimEdgeDoesNotEdit() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["--angel-gesture-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let fullscreen = app.buttons["preview.fullscreen"]
        guard wait("Gesture fixture unavailable", timeout:100, {
            fullscreen.exists && fullscreen.value as? String == "gesture-fixture"
        }) else { return }
        XCUIDevice.shared.orientation = .landscapeRight
        let tab = app.buttons["workspace.tab.timeline"]
        guard wait("Landscape timeline tab unavailable", {tab.isHittable}) else {return}
        tab.tap()
        let first = app.buttons[firstID]
        let edge = app.descendants(matching:.any)["timeline.trim.trailing"]
        let undo = app.buttons["workspace.undo"]
        // Use the real inspector, not a guessed absolute screen coordinate.
        let inspector = app.scrollViews.containing(.button,identifier:firstID).allElementsBoundByIndex
            .filter { $0.frame.width > 132 && $0.frame.height > 100 }
            .max { $0.frame.height < $1.frame.height }
        guard let inspector else { XCTFail("No mounted vertical inspector containing the clip"); return }
        for _ in 0..<4 where !first.isHittable { inspector.swipeUp() }
        guard wait("Selected clip must be visible", {first.isHittable}) else {return}
        // Focus the existing selected clip so the 44pt handle is inside
        // the lane, not the narrow-clip tools rail.
        let focus = app.buttons["timeline.focus"]
        if focus.isHittable && focus.isEnabled { focus.tap() }
        else { first.pinch(withScale:3,velocity:1) }
        guard wait("An actual inline trim handle must be visible", {
            first.isHittable && edge.isHittable && first.frame.width >= 132 &&
            first.frame.contains(CGPoint(x:edge.frame.midX,y:edge.frame.midY))
        }) else { return }
        guard let initialEnd = readTick(edge) else {XCTFail("Missing source boundary");return}
        let initialLabel = first.label
        XCTAssertFalse(undo.isEnabled)
        let origin = first.frame.midY
        func observedScroll(from y: CGFloat, by dy: CGFloat, timeout: TimeInterval = 10) -> Bool {
            let expectation = XCTNSPredicateExpectation(predicate:NSPredicate { _,_ in
                first.exists && abs(first.frame.midY-y)>12 && (first.frame.midY-y)*dy>0
            },object:nil)
            return XCTWaiter.wait(for:[expectation],timeout:timeout) == .completed
        }
        // Choose a direction that has actual scroll travel and safe screen
        // space. Neither a clamped boundary nor an unscrollable fixture is
        // allowed to masquerade as an edge gesture failure.
        var admittedDirection: CGFloat?
        for dy: CGFloat in [-76,76] {
            guard first.isHittable,
                  first.frame.midY + dy >= inspector.frame.minY + 2,
                  first.frame.midY + dy <= inspector.frame.maxY - 2 else {continue}
            let plain=first.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
            let y=first.frame.midY
            plain.press(forDuration:0.05,thenDragTo:plain.withOffset(CGVector(dx:-8,dy:dy)))
            if observedScroll(from:y,by:dy) {admittedDirection=dy;break}
        }
        guard let dy=admittedDirection else {
            XCTFail("Paired control setup failed: plain clip did not scroll the inspector");return
        }
        XCTAssertEqual(first.label,initialLabel)
        XCTAssertFalse(undo.isEnabled)
        // The inverse plain swipe returns us to a comparable geometry.
        guard first.isHittable else {XCTFail("Control swipe scrolled its source out of reach");return}
        let restore = first.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        restore.press(forDuration:0.05,thenDragTo:restore.withOffset(CGVector(dx:8,dy:-dy)))
        guard wait("Could not restore the paired swipe start geometry", {
            first.isHittable && edge.isHittable && abs(first.frame.midY-origin)<15
        }) else {return}
        guard let before = readTick(edge),abs(before-initialEnd)<0.001 else {XCTFail("Control swipe altered trim");return}
        let pairedY = first.frame.midY
        let start = edge.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        start.press(forDuration:0.05,thenDragTo:start.withOffset(CGVector(dx:-8,dy:dy)))
        let moved = observedScroll(from:pairedY,by:dy)
        let evidence = XCTAttachment(screenshot:app.screenshot())
        evidence.name="Paired trim-edge swipe";evidence.lifetime = .keepAlways;add(evidence)
        let result = XCTAttachment(string:"control dy=\(dy); edge y before=\(pairedY); after=\(first.frame.midY); source before=\(initialEnd); after=\(String(describing:readTick(edge))); Undo enabled=\(undo.isEnabled)")
        result.name="Paired swipe geometry and edit state";result.lifetime = .keepAlways;add(result)
        XCTAssertEqual(first.label,initialLabel,"Vertical navigation changed the source duration")
        XCTAssertFalse(undo.isEnabled,"Vertical navigation created edit history")
        XCTAssertTrue(moved,"Mostly vertical swipe on the trim edge did not scroll the inspector")
        guard moved, first.isHittable else {return}
        let returnSwipe = first.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        returnSwipe.press(forDuration:0.05,thenDragTo:returnSwipe.withOffset(CGVector(dx:8,dy:-dy)))
        guard wait("Trim handle not reachable after returning the inspector", {edge.isHittable}) else {return}
        guard let end = readTick(edge) else {XCTFail("Missing source boundary after paired swipe");return}
        XCTAssertEqual(end,initialEnd,accuracy:0.001)
        let deliberate = edge.coordinate(withNormalizedOffset:CGVector(dx:0.5,dy:0.5))
        deliberate.press(forDuration:0.05,thenDragTo:deliberate.withOffset(CGVector(dx:-24,dy:0)))
        guard wait("Intentional horizontal trim no longer works", {
            (self.readTick(edge) ?? initialEnd) < initialEnd-0.001 && undo.isEnabled
        }) else {return}
        undo.tap()
        XCTAssertTrue(wait("Undo did not restore the original trim", {
            abs((self.readTick(edge) ?? -1)-initialEnd)<0.001 && !undo.isEnabled
        }))
    }

    func testNativeClipAdjustmentDetails() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-adjustment-demo","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let fullscreen=app.buttons["preview.fullscreen"]
        guard wait("Adjustment fixture not mounted",timeout:100,{fullscreen.exists && fullscreen.value as? String=="gesture-fixture"}) else{return}
        let badge=app.buttons["timeline.adjustments"]
        guard reveal(badge,in:app),wait("Trim and grade must count as two edits",{badge.value as? String=="2"}) else{return}
        let before=badge.frame
        badge.tap()
        let done=app.buttons["Done"]
        guard wait("Adjustment details did not open",{done.exists && app.staticTexts["Color grade"].exists && app.staticTexts["Trim"].exists}) else{return}
        let attachment=XCTAttachment(screenshot:app.screenshot());attachment.name="Actual clip adjustment details";attachment.lifetime = .keepAlways;add(attachment)
        done.tap()
        guard wait("Adjustment details did not dismiss",{!done.exists && badge.exists && badge.isHittable}) else{return}
        XCTAssertEqual(badge.frame.minY,before.minY,accuracy:1)
        let actions=app.buttons["timeline.selected.actions"]
        guard actions.exists && actions.isHittable else{XCTFail("Selected clip actions unavailable");return}
        actions.tap()
        guard wait("Selected clip action menu did not open",{app.buttons["timeline.actions.duplicate"].exists && app.buttons["timeline.actions.trim"].exists}) else{return}
        XCTAssertGreaterThanOrEqual(app.buttons["timeline.actions.duplicate"].frame.height,44)
        XCTAssertGreaterThanOrEqual(app.buttons["timeline.actions.trim"].frame.height,44)
        let menuDone=app.buttons["timeline.actions.done"]
        guard wait("Clip action menu has no explicit escape",{menuDone.exists && menuDone.isHittable}) else{return}
        menuDone.tap()
        guard wait("Clip actions did not return to the timeline",{!menuDone.exists && actions.exists && actions.isHittable}) else{return}
        actions.tap()
        guard wait("Clip actions cannot reopen after closing",{menuDone.exists && menuDone.isHittable}) else{return}
        menuDone.tap()
        guard wait("Second dismissal did not restore the editor",{!menuDone.exists && badge.exists && badge.isHittable}) else{return}

        // Open the shipping Find command, not a seeded search result. This
        // fixture has exactly one graded clip; the other two use the same file.
        let commands = app.buttons["timeline.commands"]
        guard reveal(commands, in: app) else { XCTFail("Timeline commands unavailable"); return }
        commands.tap()
        let search = app.searchFields.firstMatch
        guard wait("Command search unavailable", {search.exists && search.isHittable}) else{return}
        search.tap()
        search.typeText("Find in timeline")
        let find = app.buttons["timeline.perform.find"]
        guard wait("Find command unavailable", {find.exists && find.isHittable && find.isEnabled}) else{return}
        find.tap()
        let scope = app.buttons["timeline.find.all"]
        let filter = app.descendants(matching: .any)["timeline.find.feature"]
        guard wait("Find did not open with live filters", {scope.exists && filter.exists && filter.isHittable}) else{return}
        filter.tap()
        let color = app.buttons["Color grade"]
        guard wait("Color-grade filter not accessible", {color.exists && color.isHittable}) else{return}
        color.tap()
        let result = app.buttons["timeline.find.reveal.0.600"]
        let others = ["timeline.find.reveal.0.1500", "timeline.find.reveal.2.2400"]
        let count = app.descendants(matching: .any)["timeline.find.count"]
        guard wait("Find and the clip badge must agree on active edits", {
            count.exists && count.label.lowercased() == "1 results · timeline order" &&
                result.exists && result.isHittable && result.label.contains("Color grade") &&
                result.label.contains("Trim") && others.allSatisfy{ !app.buttons[$0].exists }
        }) else{return}
        let found = XCTAttachment(screenshot: app.screenshot())
        found.name = "Actual timeline Find filtered to active color grade"
        found.lifetime = .keepAlways; add(found)
        result.tap()
        guard wait("Reveal did not return to selected clip", {
            !scope.exists && badge.exists && badge.value as? String == "2" &&
                !app.buttons["workspace.undo"].isEnabled
        }) else{return}
    }

}
