import XCTest
@testable import EditingCore

final class BackgroundExportSnapshotTests:XCTestCase {
    private func fixture()->Project {
        let asset=MediaAsset(filename:"image.png",kind:.image,durationTicks:600)
        return Project(assets:[asset],clips:[Clip(assetID:asset.id,sourceDurationTicks:600)],canvasWidth:1920,canvasHeight:1080)
    }
    func testSnapshotDoesNotFollowEditsOrOtherProject()throws {
        var current=fixture()
        let captured=try BackgroundExportSnapshot(projectKey:"one",project:current)
        XCTAssertTrue(captured.matches(projectKey:"one",project:current))
        XCTAssertFalse(captured.matches(projectKey:"two",project:current))
        current.canvasWidth=1080;current.canvasHeight=1920
        XCTAssertFalse(captured.matches(projectKey:"one",project:current))
        XCTAssertEqual(captured.project.canvasWidth,1920)
        XCTAssertEqual(captured.project.canvasHeight,1080)
        XCTAssertEqual(captured.project.clips,current.clips)
        XCTAssertNoThrow(try BackgroundExportSnapshot(projectKey:"one",project:current))
    }
    func testLimitAndEmptyOrUnsupportedRequests()throws {
        var current=fixture();current.canvasWidth=1920;current.canvasHeight=1920
        XCTAssertThrowsError(try BackgroundExportSnapshot(projectKey:"one",project:current))
        current.canvasWidth=3840;current.canvasHeight=2160
        XCTAssertThrowsError(try BackgroundExportSnapshot(projectKey:"one",project:current))
        XCTAssertThrowsError(try BackgroundExportSnapshot(projectKey:"one",project:Project()))
        current=fixture()
        XCTAssertThrowsError(try BackgroundExportSnapshot(projectKey:"one",project:current,captionStyle:.classic))
    }
}
