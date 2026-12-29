// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class BatchCutoutPixelMathTests: XCTestCase {
    func testFractionalAlphaAndSoftPlateauAreNotInflatedByOutline() throws {
        let source = BatchCutoutPixelMath.Pixel(red: 128, green: 64, blue: 0, alpha: 128)
        let cutout = try XCTUnwrap(BatchCutoutPixelMath.cutout(source, matte: 128))
        XCTAssertEqual(cutout, .init(red: 64, green: 32, blue: 0, alpha: 64))
        XCTAssertEqual(BatchCutoutPixelMath.whiteOutline(cutout, expandedAlpha: 64), cutout)
        XCTAssertEqual(BatchCutoutPixelMath.whiteOutline(cutout, expandedAlpha: 128), .init(red: 128, green: 96, blue: 64, alpha: 128))
        XCTAssertNil(BatchCutoutPixelMath.whiteOutline(cutout, expandedAlpha: 63))
    }

    func testOpaqueInteriorAndTransparentHoleHaveExactPremultipliedValues() {
        let opaque = BatchCutoutPixelMath.Pixel(red: 250, green: 30, blue: 77, alpha: 255)
        XCTAssertEqual(BatchCutoutPixelMath.cutout(opaque, matte: 255), opaque)
        XCTAssertEqual(BatchCutoutPixelMath.whiteOutline(opaque, expandedAlpha: 255), opaque)
        let clear = BatchCutoutPixelMath.Pixel(red: 0, green: 0, blue: 0, alpha: 0)
        XCTAssertEqual(BatchCutoutPixelMath.cutout(clear, matte: 255), clear)
        XCTAssertEqual(BatchCutoutPixelMath.whiteOutline(clear, expandedAlpha: 0), clear)
        XCTAssertEqual(BatchCutoutPixelMath.whiteOutline(clear, expandedAlpha: 255), .init(red: 255, green: 255, blue: 255, alpha: 255))
        XCTAssertNil(BatchCutoutPixelMath.cutout(.init(red: 255, green: 0, blue: 0, alpha: 128), matte: 255))
    }

    func testAllEightExactEXIFOrientationsOnAsymmetricRaster() throws {
        let source = Array(1...6) // 3×2 rows [1,2,3], [4,5,6]
        let expected = [[1,2,3,4,5,6],[3,2,1,6,5,4],[6,5,4,3,2,1],[4,5,6,1,2,3],
                        [1,4,2,5,3,6],[4,1,5,2,6,3],[6,3,5,2,4,1],[3,6,2,5,1,4]]
        for (index, orientation) in BatchCutoutEXIFOrientation.allCases.enumerated() {
            var result = Array(repeating: 0, count: 6)
            for y in 0..<2 { for x in 0..<3 {
                let offset = try XCTUnwrap(orientation.destinationIndex(x: x, y: y, width: 3, height: 2))
                result[offset] = source[y*3+x]
            } }
            XCTAssertEqual(result, expected[index], "orientation \(orientation)")
            XCTAssertEqual(orientation.swapsAxes, index >= 4)
        }
        XCTAssertNil(BatchCutoutEXIFOrientation.right.destinationIndex(x: 0, y: 0, width: Int.max, height: 1))
    }
    func testAllCoveragePairsRemainBoundedAndMonotone() {
        for a in 0...255 {
            let source = BatchCutoutPixelMath.Pixel(red: UInt8(a), green: 0, blue: UInt8(a), alpha: UInt8(a))
            for m in 0...255 {
                let cutout = BatchCutoutPixelMath.cutout(source, matte: UInt8(m))!
                XCTAssertTrue(cutout.isPremultiplied)
                XCTAssertLessThanOrEqual(cutout.alpha, source.alpha)
                let outlined = BatchCutoutPixelMath.whiteOutline(cutout, expandedAlpha: 255)!
                XCTAssertTrue(outlined.isPremultiplied)
                XCTAssertEqual(outlined.alpha, 255)
            }
        }
    }
}
