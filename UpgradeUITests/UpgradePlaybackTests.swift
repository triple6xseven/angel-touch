import XCTest

/// The host seeds and saves two projects with the rebuilt prior app, then
/// installs the optimized Release candidate over that exact data container.
/// No test-only app arguments or debug-only accessibility values are used.
final class UpgradePlaybackTests: PickerTestSupport {
    func testNativeInPlaceUpgradeOldProjectsAndFreshImport() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = app()
        app.launch()
        let projects = app.buttons["Projects"]
        guard wait("Projects missing after in-place upgrade",app:app,{projects.isHittable}) else{return}
        projects.tap()
        let rows = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'project.open.'"))
        guard wait("Expected both prior app drafts, not an empty or replaced container",app:app,{rows.count == 2}) else{return}
        let identifiers = rows.allElementsBoundByIndex.map(\.identifier)
        guard Set(identifiers).count == 2 else {XCTFail("Duplicate project row");return}
        let preview = app.buttons["preview.fullscreen"]
        let oldClip = app.buttons["timeline.clip.80000000-0000-0000-0000-000000000001"]
        var kinds = Set<String>()
        for identifier in identifiers {
            let row = app.buttons[identifier]
            guard wait("Old project is not reachable",app:app,{row.exists && row.isHittable}) else{return}
            row.tap()
            guard wait("Old project did not reopen",app:app,timeout:120,{preview.exists && oldClip.exists}) else{return}
            let label = oldClip.label.lowercased()
            let kind = label.contains(".png,") ? "image" : (label.contains(".mov,") || label.contains(".mp4,") ? "video" : "")
            guard !kind.isEmpty, kinds.insert(kind).inserted else {XCTFail("Wrong reopened source type: " + label);return}
            // The first saved clip is the default selection, and tapping it
            // again opens its context menu. Leave selection unchanged and
            // require video time to progress beyond the leading black gap.
            guard assertTransport(app,kind:kind,requireStill:true,minimumClock:1.15) else{return}
            XCUIDevice.shared.orientation = .landscapeLeft
            guard wait("Landscape editor failed after opening old project",app:app,timeout:30,{
                app.frame.width > app.frame.height && preview.exists && app.buttons["Back to Projects"].exists
            }) else{return}
            XCUIDevice.shared.orientation = .portrait
            guard wait("Portrait editor did not recover",app:app,{preview.exists && oldClip.exists}) else{return}
            let evidence = XCTAttachment(screenshot:app.screenshot())
            evidence.name = "Reopened baseline " + kind; evidence.lifetime = .keepAlways; add(evidence)
            print("ANGEL_UPGRADE_OPENED|\(identifier.dropFirst("project.open.".count))|\(kind)")
            let back = app.buttons["Back to Projects"]
            for _ in 0..<4 where !back.isHittable { app.swipeDown() }
            guard wait("Cannot exit restored editor",app:app,{back.isHittable}) else{return}
            back.tap()
            guard wait("Old project list was lost after closing editor",app:app,{rows.count == 2}) else{return}
        }
        XCTAssertEqual(kinds,Set(["image","video"]))
        guard home(app) else{return}
        app.buttons["home.videoEditor"].tap()
        guard choose("Video",multiple:true,app:app) else{return}
        let commit = app.buttons["home.import.commit"]
        guard wait("Neither committed editor nor visible import review",app:app,timeout:120,{
            preview.exists || (commit.isHittable && commit.isEnabled)
        }) else{return}
        if !preview.exists { commit.tap() }
        guard wait("Fresh movie did not mount",app:app,timeout:120,{preview.exists}),
              assertTransport(app,kind:"video") else{return}
        let back = app.buttons["Back to Projects"]
        guard wait("Cannot return from fresh import",app:app,{back.isHittable}) else{return}
        back.tap()
        guard wait("Fresh movie was not saved",app:app,{rows.count == 3}) else{return}
        let fresh = Set(rows.allElementsBoundByIndex.map(\.identifier)).subtracting(identifiers)
        guard fresh.count == 1, let id = fresh.first else {XCTFail("Missing distinct fresh draft");return}
        app.terminate(); app.launch()
        guard wait("Projects missing after Release relaunch",app:app,{projects.isHittable}) else{return}
        projects.tap()
        let row = app.buttons[id]
        guard wait("Fresh draft lost after relaunch",app:app,{row.isHittable}) else{return}
        row.tap()
        guard wait("Fresh draft preview did not reopen",app:app,timeout:120,{preview.exists}),
              assertTransport(app,kind:"video") else{return}
        print("ANGEL_UPGRADE_FRESH_IMPORT|\(id.dropFirst("project.open.".count))")
    }
}
