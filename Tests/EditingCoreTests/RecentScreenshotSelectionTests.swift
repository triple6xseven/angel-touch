import XCTest
@testable import EditingCore

final class RecentScreenshotSelectionTests:XCTestCase {
    func testLatestAndAdditionalFiveAreExplicitAndOrdered() {
        var selection=RecentScreenshotSelection(["newest","older","older","third","fourth","fifth","sixth","seventh"])
        XCTAssertEqual(selection.candidates,["newest","older","third","fourth","fifth","sixth"])
        XCTAssertEqual(selection.orderedIDs,["newest"])
        selection.toggle("fourth");selection.toggle("older")
        XCTAssertEqual(selection.orderedIDs,["newest","older","fourth"])
        selection.toggle("not admitted");XCTAssertEqual(selection.orderedIDs.count,3)
        selection.includeAll();XCTAssertEqual(selection.orderedIDs,selection.candidates)
        selection.selectLatest();XCTAssertEqual(selection.orderedIDs,["newest"])
        selection.clear();XCTAssertTrue(selection.orderedIDs.isEmpty)
    }
    func testEmptyAndBoundedIdentifiers() {
        let selection=RecentScreenshotSelection(["",String(repeating:"x",count:1025)])
        XCTAssertTrue(selection.candidates.isEmpty)
        XCTAssertTrue(selection.orderedIDs.isEmpty)
    }
}
