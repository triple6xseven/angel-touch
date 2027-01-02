import XCTest

/// Run only on a fresh Simulator whose data was written by the rebuilt
/// Build297 app before the candidate was installed over it. Never synthesize
/// the prior project in the candidate. The host checks both exact project IDs
/// and original bytes against its pre-install manifest.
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
        var kinds = Set<String>()
        for identifier in identifiers {
            let row = app.buttons[identifier]
            guard wait("Old project is not reachable",app:app,{row.exists && row.isHittable}) else{return}
            row.tap()
            let preview = app.buttons["preview.fullscreen"]
            guard wait("Old project did not reopen",app:app,timeout:120,{
                guard let value = preview.value as? String else{return false}
                return preview.exists && value.hasPrefix("picker|") && value.hasSuffix("|3")
            }), let value = preview.value as? String else{return}
            let parts = value.split(separator:"|").map(String.init)
            guard parts.count == 4, identifier == "project.open."+parts[1],
                  ["image","video"].contains(parts[2]), kinds.insert(parts[2]).inserted else {
                XCTFail("Wrong reopened project identity or source type");return
            }
            guard assertTransport(app,kind:parts[2],requireStill:true) else{return}
            let previewEvidence = XCTAttachment(screenshot:app.screenshot())
            previewEvidence.name = "Reopened baseline " + parts[2]
            previewEvidence.lifetime = .keepAlways; add(previewEvidence)
            print("ANGEL_UPGRADE_OPENED|\(parts[1])|\(parts[2])")
            let back = app.buttons["Back to Projects"]
            guard wait("Cannot exit restored editor",app:app,{back.isHittable}) else{return}
            back.tap()
            guard wait("Old project list was lost after closing editor",app:app,{rows.count == 2}) else{return}
        }
        XCTAssertEqual(kinds,Set(["image","video"]))
        guard home(app) else{return}
        app.buttons["home.videoEditor"].tap()
        guard choose("Video",multiple:true,app:app),let fresh = projectIdentity(app,kind:"video"),
              assertTransport(app,kind:"video") else{return}
        XCTAssertFalse(identifiers.contains("project.open."+fresh))
        print("ANGEL_UPGRADE_FRESH_IMPORT|\(fresh)")
    }
}
