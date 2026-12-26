import XCTest
@testable import EditingCore

final class CanvasResolutionTests: XCTestCase {
    func testNativeAndStandard8KDimensions() throws {
        for portrait in [false, true] {
            let size = try XCTUnwrap(CanvasResolution.standard(shortSide: 4320, portrait: portrait))
            XCTAssertEqual(size.width, portrait ? 4320 : 7680)
            XCTAssertEqual(size.height, portrait ? 7680 : 4320)
            XCTAssertTrue(size.exceedsUHD)
            XCTAssertEqual(size.previewScale, 0.25)
        }
        let native = try XCTUnwrap(CanvasResolution(width: 3018, height: 1392))
        XCTAssertEqual(native.width, 3018)
        XCTAssertEqual(native.height, 1392)
        XCTAssertEqual(native.previewScale, 1920.0 / 3018.0, accuracy: 1e-8)
        XCTAssertFalse(native.exceedsUHD)
    }
    func testBadDimensionsAndNoUnboundedArithmetic() {
        for (w, h) in [(0, 1080), (1081, 1920), (7680, 7680), (Int.max, Int.max), (8192, 4320)] {
            XCTAssertNil(CanvasResolution(width: w, height: h))
        }
        XCTAssertEqual(CanvasResolution(width: 1920, height: 1080)?.previewScale, 1)
        XCTAssertFalse(CanvasResolution(width: 3840, height: 2160)!.exceedsUHD)
        XCTAssertNil(CanvasResolution.standard(shortSide: 0, portrait: false))
    }
}
