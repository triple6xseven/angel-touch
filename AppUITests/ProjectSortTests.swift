// SPDX-License-Identifier: MIT
import XCTest

final class ProjectSortTests:XCTestCase {
    private func wait(_ message:String,timeout:TimeInterval=40,_ condition:@escaping ()->Bool)->Bool {
        let predicate=NSPredicate {_,_ in condition()}
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout)
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }

    func testNativeProjectSortSurvivesNavigation() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-project-sort-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let sort=app.buttons["projects.sort"],search=app.textFields["projects.search"]
        guard wait("Projects library did not mount",timeout:100,{sort.isHittable && search.isHittable && sort.value as? String=="Recently edited"}) else {return}
        sort.tap()
        let largest=app.buttons["Largest projects"]
        guard wait("Sort option not visible",{largest.isHittable}) else {return}
        largest.tap()
        guard wait("Largest sort did not apply",{sort.value as? String=="Largest projects"}) else {return}
        search.tap();search.typeText("Sort persistence fixture")
        let fixture=app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@","projects.row.")).matching(NSPredicate(format:"label CONTAINS %@","Sort persistence fixture")).firstMatch
        guard wait("Named real draft not available",{fixture.isHittable}) else {return}
        fixture.tap()
        let back=app.buttons["Back to Projects"],preview=app.buttons["preview.fullscreen"]
        guard wait("Saved draft did not open",{back.isHittable && preview.exists}) else {return}
        back.tap()
        guard wait("Sort reset after project navigation",{sort.isHittable && sort.value as? String=="Largest projects"}) else {return}
        let reopenedQuery=search.value as? String
        XCTAssertTrue(reopenedQuery=="" || reopenedQuery==search.placeholderValue,"Search must not persist.")
        let attachment=XCTAttachment(screenshot:app.screenshot());attachment.name="Project sort after returning from editor";attachment.lifetime = .keepAlways;add(attachment)
        sort.tap()
        let smallest=app.buttons["Smallest projects"]
        guard wait("Smallest sort option not reachable",{smallest.isHittable}) else {return}
        smallest.tap()
        guard wait("Smallest sort did not apply",{sort.value as? String=="Smallest projects"}) else {return}
        // Restore the disposable simulator's default for other tests.
        sort.tap();app.buttons["Recently edited"].tap()
    }
}
