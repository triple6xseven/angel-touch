import XCTest
@testable import EditingCore

final class RetimedExportCoverageTests: XCTestCase {
    func testNativeBuild263TruncatedPictureAndAudioCannotPublish() {
        // Actual native 13.5s graph: video 13.3666667 and audio 6.6633333s.
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8020,pictureEnd:8020,
                                                     expectedAudioEnd:8100,audioEnd:3998))
        // Correct movie duration alone cannot conceal an early audio or picture EOF.
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:8100,audioEnd:3998))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8020,
                                                     expectedAudioEnd:8100,audioEnd:8100))
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                    expectedAudioEnd:8100,audioEnd:8100))
    }

    func testAuthoredTrailingSilenceAndAACRoundingRemainValid() {
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                    expectedAudioEnd:4000,audioEnd:3990))
        XCTAssertTrue(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8090,
                                                    expectedAudioEnd:8100,audioEnd:8074))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8090,
                                                     expectedAudioEnd:8100,audioEnd:8073))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:4000,audioEnd:nil))
        XCTAssertFalse(RetimedExportCoverage.accepts(duration:8100,container:8100,pictureEnd:8100,
                                                     expectedAudioEnd:nil,audioEnd:1))
    }
}
