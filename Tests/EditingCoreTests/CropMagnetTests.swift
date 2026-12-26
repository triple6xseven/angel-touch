import Foundation
import XCTest
@testable import EditingCore

final class CropMagnetTests: XCTestCase {
    private func coordinate(_ index: Int, _ pixels: Int) -> Double {
        Double(index) / Double(pixels)
    }

    func testOneTwoThreePixelEditsOnFullHDAndOddSources() throws {
        for n in [1080, 1920, 719, 1019, 4093] {
            for depth in 1...3 {
                let left = coordinate(depth, n), right = coordinate(n - depth, n)
                let cases: [(CropEdge, Double, Double, Double, Int)] = [
                    (.left, left, 1, 0, depth), (.top, left, 1, 0, depth),
                    (.right, right, 0, 1, -depth), (.bottom, right, 0, 1, -depth)
                ]
                for (edge, expected, opposite, initial, delta) in cases {
                    let proposed = expected + coordinate(1, n) * 0.15
                    XCTAssertEqual(
                        try XCTUnwrap(CropMagnet.position(proposed: proposed, opposite: opposite,
                            edge: edge, pixelCount: n)), expected)
                    XCTAssertEqual(
                        try XCTUnwrap(CropMagnet.nudge(current: initial, opposite: opposite,
                            edge: edge, pixelCount: n, delta: delta)), expected)
                    XCTAssertEqual(
                        try XCTUnwrap(CropMagnet.nudge(current: expected, opposite: opposite,
                            edge: edge, pixelCount: n, delta: -delta)), initial)
                }
            }
        }
    }

    func testClampsToImageAndPreservesOneSourcePixel() {
        for n in [1, 2, 3, 17, 100, 1080] {
            XCTAssertEqual(CropMagnet.position(proposed: -7, opposite: 1, edge: .left, pixelCount: n), 0)
            XCTAssertEqual(CropMagnet.position(proposed: 7, opposite: 0, edge: .right, pixelCount: n), 1)
            XCTAssertEqual(CropMagnet.position(proposed: 7, opposite: 1, edge: .top, pixelCount: n),
                           coordinate(n - 1, n))
            XCTAssertEqual(CropMagnet.position(proposed: -7, opposite: 0, edge: .bottom, pixelCount: n),
                           coordinate(1, n))
        }
        XCTAssertNil(CropMagnet.position(proposed: 0, opposite: 0.99, edge: .left, pixelCount: 1))
        XCTAssertNil(CropMagnet.position(proposed: 1, opposite: 0.01, edge: .right, pixelCount: 1))
    }

    func testOffGridOppositeDoesNotMoveOrRoundToUnsafeBoundary() {
        XCTAssertEqual(CropMagnet.position(proposed: 1, opposite: 0.25, edge: .left, pixelCount: 10), 0.1)
        XCTAssertEqual(CropMagnet.position(proposed: 0, opposite: 0.25, edge: .right, pixelCount: 10), 0.4)
        XCTAssertEqual(CropMagnet.nudge(current: 0, opposite: 0.25, edge: .left, pixelCount: 10, delta: 9), 0.1)
        XCTAssertEqual(CropMagnet.nudge(current: 1, opposite: 0.25, edge: .right, pixelCount: 10, delta: -9), 0.4)

        // Canonical 29/100 multiplies back to just below 29 in binary floating point.
        let boundary = coordinate(29, 100)
        XCTAssertEqual(CropMagnet.position(proposed: 1, opposite: boundary, edge: .left, pixelCount: 100),
                       coordinate(28, 100))
        XCTAssertEqual(CropMagnet.position(proposed: 0, opposite: boundary, edge: .right, pixelCount: 100),
                       coordinate(30, 100))
        // An actual one-ULP difference from the canonical grid is off-grid, not a fuzzy match.
        XCTAssertEqual(CropMagnet.position(proposed: 1, opposite: boundary.nextDown, edge: .left, pixelCount: 100),
                       coordinate(27, 100))
        XCTAssertEqual(CropMagnet.position(proposed: 0, opposite: boundary.nextUp, edge: .right, pixelCount: 100),
                       coordinate(31, 100))
    }

    func testNearestTieAndFractionalCurrentSnapBeforeNudging() {
        XCTAssertEqual(CropMagnet.position(proposed: 0.125, opposite: 1, edge: .left, pixelCount: 4), 0.25)
        XCTAssertEqual(CropMagnet.position(proposed: 0.124, opposite: 1, edge: .left, pixelCount: 4), 0)
        XCTAssertEqual(CropMagnet.nudge(current: 0.26, opposite: 0, edge: .right, pixelCount: 10, delta: 1), 0.4)
        XCTAssertEqual(CropMagnet.nudge(current: 0.26, opposite: 0, edge: .right, pixelCount: 10, delta: -1), 0.2)
        XCTAssertEqual(CropMagnet.nudge(current: 0.26, opposite: 1, edge: .left, pixelCount: 10, delta: 0), 0.3)
    }

    func testNudgeSaturatesAtIntLimitsAndImpossibleSpansAreRejected() {
        XCTAssertEqual(CropMagnet.nudge(current: 0.5, opposite: 1, edge: .left, pixelCount: 1920, delta: Int.max),
                       coordinate(1919, 1920))
        XCTAssertEqual(CropMagnet.nudge(current: 0.5, opposite: 0, edge: .right, pixelCount: 1920, delta: Int.min),
                       coordinate(1, 1920))
        XCTAssertNil(CropMagnet.position(proposed: 0, opposite: 0.001, edge: .left, pixelCount: 100))
        XCTAssertNil(CropMagnet.nudge(current: 1, opposite: 0.999, edge: .right, pixelCount: 100, delta: 1))
    }

    func testInvalidCoordinatesAndDimensions() {
        for n in [0, -1, Int.min] {
            XCTAssertNil(CropMagnet.position(proposed: 0, opposite: 1, edge: .left, pixelCount: n))
            XCTAssertNil(CropMagnet.nudge(current: 0, opposite: 1, edge: .left, pixelCount: n, delta: 1))
        }
        for x in [Double.nan, .infinity, -.infinity] {
            XCTAssertNil(CropMagnet.position(proposed: x, opposite: 1, edge: .left, pixelCount: 8))
            XCTAssertNil(CropMagnet.position(proposed: 0, opposite: x, edge: .left, pixelCount: 8))
            XCTAssertNil(CropMagnet.nudge(current: x, opposite: 1, edge: .left, pixelCount: 8, delta: 1))
        }
        for x in [-0.01, 1.01] {
            XCTAssertNil(CropMagnet.position(proposed: 0, opposite: x, edge: .left, pixelCount: 8))
            XCTAssertNil(CropMagnet.nudge(current: x, opposite: 1, edge: .left, pixelCount: 8, delta: 1))
        }
        if Int.bitWidth >= 64 {
            let exact = try? XCTUnwrap(Int(exactly: UInt64(1) << 53))
            if let exact {
                XCTAssertEqual(CropMagnet.nudge(current: 0, opposite: 1,
                    edge: .left, pixelCount: exact, delta: 1), coordinate(1, exact))
                XCTAssertNil(CropMagnet.position(proposed: 0, opposite: 1, edge: .left, pixelCount: exact + 1))
            } else {
                XCTFail("Expected an exactly representable grid count on 64-bit platforms")
            }
            XCTAssertNil(CropMagnet.nudge(current: 0, opposite: 1, edge: .left, pixelCount: Int.max, delta: 1))
        }
    }

    func testEverySmallGridMatchesBruteForceLegalNearestCoordinate() throws {
        for n in [1, 2, 3, 7, 11, 17, 31] {
            for k in 0...n {
                for fraction in [0.0, 0.25, 0.75] where Double(k) + fraction <= Double(n) {
                    let opposite = (Double(k) + fraction) / Double(n)
                    for edge in [CropEdge.left, .right, .top, .bottom] {
                        let lower = edge == .left || edge == .top
                        let legal = (0...n).filter { i in
                            lower ? i < n && coordinate(i + 1, n) <= opposite
                                  : i > 0 && coordinate(i - 1, n) >= opposite
                        }
                        for proposalIndex in -1...(n+1) {
                            let proposed = (Double(proposalIndex) + 0.17) / Double(n)
                            let target = min(1, max(0, proposed))
                            // Enumerate the legal grid instead of copying the production search.
                            let best = legal.min { a, b in
                                let da = abs(coordinate(a, n) - target), db = abs(coordinate(b, n) - target)
                                return da == db ? a > b : da < db
                            }
                            let actual = CropMagnet.position(proposed: proposed, opposite: opposite,
                                                               edge: edge, pixelCount: n)
                            XCTAssertEqual(actual, best.map { coordinate($0, n) },
                                "n=\(n) opposite=\(opposite) proposal=\(proposed) edge=\(edge)")
                        }
                    }
                }
            }
        }
    }

    func testCornerOnlyMatteIsNotAWholeRemovableBorder() {
        for depth in 1...3 {
            for tone: UInt8 in [0, 255] {
                for (w, h) in [(7, 7), (12, 16), (37, 19)] {
                    var pixels: [UInt8] = []
                    for y in 0..<h {
                        for x in 0..<w {
                            // All four corners are matte; valuable colored content
                            // touches the middle of every edge, even at depth=3.
                            let corner = (x < depth || x >= w-depth) && (y < depth || y >= h-depth)
                            if corner { pixels.append(contentsOf: [tone, tone, tone, 255]) }
                            else { pixels.append(contentsOf: [79, 122, 167, 255]) }
                        }
                    }
                    let result = SmartCrop.detect(rgba: pixels, width: w, height: h)
                    XCTAssertEqual(result.reason, .noReliableBorder)
                    XCTAssertEqual(result.rect, PixelRect(x: 0, y: 0, width: w, height: h))
                    XCTAssertFalse(result.didCrop)
                }
            }
        }
    }
}
