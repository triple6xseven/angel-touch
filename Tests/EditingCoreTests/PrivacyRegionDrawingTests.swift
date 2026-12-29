// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PrivacyRegionDrawingTests:XCTestCase {
    func testDrawFromAnyCornerAndClipAtImageBoundary() throws {
        for (x,y,ex,ey) in [(0.2,0.3,0.8,0.9),(0.8,0.9,0.2,0.3),(0.2,0.9,0.8,0.3),(0.8,0.3,0.2,0.9)] {
            let r=try XCTUnwrap(PrivacyRegionDrawing.region(startX:x,startY:y,endX:ex,endY:ey))
            XCTAssertEqual(r.x,0.2,accuracy:1e-12);XCTAssertEqual(r.y,0.3,accuracy:1e-12)
            XCTAssertEqual(r.width,0.6,accuracy:1e-12);XCTAssertEqual(r.height,0.6,accuracy:1e-12)
        }
        let clipped=try XCTUnwrap(PrivacyRegionDrawing.region(startX:0.4,startY:0.25,endX:2,endY:-1))
        XCTAssertEqual(clipped.x,0.4,accuracy:1e-12);XCTAssertEqual(clipped.y,0,accuracy:1e-12)
        XCTAssertEqual(clipped.width,0.6,accuracy:1e-12);XCTAssertEqual(clipped.height,0.25,accuracy:1e-12)
    }

    func testRejectTapThinLinesNonFiniteAndOutsideStart() {
        for (x,y,ex,ey) in [(0.4,0.4,0.4,0.4),(0.4,0.4,0.41,0.9),(-0.2,0.5,0.8,0.8),
                           (0.4,1.1,0.5,0.5),(.nan,0.1,0.5,0.9),(0.4,0.5,.infinity,0.9)] {
            XCTAssertNil(PrivacyRegionDrawing.region(startX:x,startY:y,endX:ex,endY:ey))
        }
    }
}
