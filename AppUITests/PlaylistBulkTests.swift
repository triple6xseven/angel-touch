import XCTest

final class PlaylistBulkTests:XCTestCase {
    private func wait(_ message:String,timeout:TimeInterval=40,app:XCUIApplication?=nil,_ predicate:@escaping ()->Bool)->Bool {
        let condition=NSPredicate {_,_ in predicate()}
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:condition,object:nil)],timeout:timeout)
        if result != .completed, let app {
            let tree=app.debugDescription
            print("PLAYLIST_BULK_AX_FAILURE: \(message)\n\(tree)")
            let snapshot=XCTAttachment(screenshot:app.screenshot())
            snapshot.name="Playlist · failure · "+message;snapshot.lifetime = .keepAlways;add(snapshot)
        }
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }
    func testNativePlaylistFromFilteredSounds() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-playlist-bulk-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let bulk=app.buttons["sound.playlist.fromResults"]
        let favorite=app.buttons["sound.favorites"]
        guard wait("Real isolated library did not load",timeout:100,{bulk.exists && bulk.label.contains("3") && favorite.isHittable}) else {return}
        favorite.tap()
        guard wait("Favorite filter did not reduce selection",{bulk.label.contains("2") && bulk.isHittable}) else {return}
        bulk.tap()
        let name=app.textFields["sound.playlists.name"],create=app.buttons["sound.playlists.create"]
        guard wait("Captured playlist setup did not open",app:app,{name.exists && app.staticTexts["2 captured sounds in display order"].exists}) else {return}
        XCTAssertTrue(app.staticTexts["Kick one"].exists && app.staticTexts["Kick two"].exists)
        XCTAssertFalse(app.staticTexts["Voice note"].exists)
        let capture=XCTAttachment(screenshot:app.screenshot());capture.name="Create playlist from filtered sounds";capture.lifetime = .keepAlways;add(capture)
        name.tap();name.typeText("Quick kicks")
        guard wait("Typed playlist name was not delivered",app:app,{name.value as? String == "Quick kicks"}) else {return}
        // The toolbar action must stay accessible even with the keyboard
        // showing; do not scroll, dismiss it or retry by relaunching.
        guard wait("Create playlist not reachable",app:app,{create.isHittable && create.isEnabled}) else {return}
        let keyboard=XCTAttachment(screenshot:app.screenshot())
        keyboard.name="Playlist name entered · Create reachable";keyboard.lifetime = .keepAlways;add(keyboard)
        create.tap()
        let filter=app.buttons["sound.playlist.filter"]
        guard wait("New playlist did not select",{filter.exists && filter.label.contains("Quick kicks") && favorite.isHittable}) else {return}
        favorite.tap()
        guard wait("Playlist lost captured membership",{bulk.exists && bulk.label.contains("2")}) else {return}
        XCTAssertFalse(app.staticTexts["Voice note"].exists)
        let result=XCTAttachment(screenshot:app.screenshot());result.name="Filtered playlist after clearing favorites";result.lifetime = .keepAlways;add(result)
    }
}
