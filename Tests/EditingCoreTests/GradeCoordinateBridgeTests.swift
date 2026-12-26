// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class GradeCoordinateBridgeTests: XCTestCase {
    private typealias Bridge = GradeCoordinateBridge
    private typealias Rect = Bridge.Rect
    private typealias Size = Bridge.Size
    private typealias Affine = Bridge.Affine

    private func rawMap(_ t: Affine, _ p: (Double, Double)) -> (Double, Double) {
        (t.a * p.0 + t.c * p.1 + t.tx, t.b * p.0 + t.d * p.1 + t.ty)
    }

    private func assertRect(_ actual: Rect, _ expected: Rect, accuracy: Double = 1e-8,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.x, expected.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.width, expected.width, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, accuracy: accuracy, file: file, line: line)
    }

    private func rawCorners(_ r: Rect) -> [(Double, Double)] {
        [(r.x, r.y), (r.maxX, r.y), (r.maxX, r.maxY), (r.x, r.maxY)]
    }

    /// Independent reference: transform original top-left source corners with
    /// the specified raw transform, bound in top-left output coordinates, then
    /// reflect the already-computed output rectangle. It neither calculates the
    /// conjugated affine coefficients nor uses the flipped source crop.
    private func referenceDestination(_ raw: Rect, transform: Affine, canvas: Size) -> Rect {
        let corners = rawCorners(raw).map { rawMap(transform, $0) }
        let l = max(0, corners.map(\.0).min()!)
        let r = min(canvas.width, corners.map(\.0).max()!)
        let t = max(0, corners.map(\.1).min()!)
        let b = min(canvas.height, corners.map(\.1).max()!)
        return Rect(x: l, y: canvas.height - b, width: r - l, height: b - t)
    }

    func testAllEightOrientationsWithFractionalCropScalingAndShift() throws {
        let source = Size(width: 1920, height: 1080)
        let canvas = Size(width: 1080, height: 1920)
        let crop = Rect(x: 123.25, y: 87.75, width: 513.5, height: 337.125)
        let orientations: [(Double, Double, Double, Double)] = [
            (1, 0, 0, 1), (0, 1, -1, 0), (-1, 0, 0, -1), (0, -1, 1, 0),
            (-1, 0, 0, 1), (1, 0, 0, -1), (0, 1, 1, 0), (0, -1, -1, 0)
        ]
        for (a, b, c, d) in orientations {
            // Construct a shifted, non-unit transform independently of the
            // conjugation. Distinct x/y scales catch swapped rotation terms.
            let unshifted = Affine(a: a * 1.25, b: b * 0.85, c: c * 1.25, d: d * 0.85, tx: 0, ty: 0)
            let corners = rawCorners(crop).map { rawMap(unshifted, $0) }
            let left = corners.map(\.0).min()!, right = corners.map(\.0).max()!
            let top = corners.map(\.1).min()!, bottom = corners.map(\.1).max()!
            let transform = Affine(a: unshifted.a, b: unshifted.b, c: unshifted.c, d: unshifted.d,
                tx: (canvas.width - (right - left)) * 0.5 - left + 0.125,
                ty: (canvas.height - (bottom - top)) * 0.5 - top - 0.75)
            let mapping = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
                                                       rawCrop: crop, rawToCanvas: transform))
            assertRect(mapping.sourceCrop, Rect(x: crop.x, y: source.height - crop.maxY,
                                               width: crop.width, height: crop.height))
            assertRect(mapping.destinationClip, referenceDestination(crop, transform: transform, canvas: canvas))
            // Point-by-point oracle: use T on raw points, then flip its result;
            // compare with mapped CI points. Corners + asymmetric interior points.
            let points = rawCorners(crop) + [(crop.x + 0.2 * crop.width, crop.y + 0.7 * crop.height),
                                           (crop.x + 0.8 * crop.width, crop.y + 0.1 * crop.height)]
            for point in points {
                let expected = rawMap(transform, point)
                let actual = rawMap(mapping.sourceToCanvas, (point.0, source.height - point.1))
                XCTAssertEqual(actual.0, expected.0, accuracy: 1e-8)
                XCTAssertEqual(actual.1, canvas.height - expected.1, accuracy: 1e-8)
            }
        }
    }

    func testNilCropAndLetterboxUseFullSourceHeight() throws {
        let source = Size(width: 100, height: 60), canvas = Size(width: 100, height: 100)
        let transform = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 20)
        let mapping = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
                                                   rawCrop: nil, rawToCanvas: transform))
        assertRect(mapping.sourceCrop, Rect(x: 0, y: 0, width: 100, height: 60))
        assertRect(mapping.destinationClip, Rect(x: 0, y: 20, width: 100, height: 60))
        XCTAssertEqual(mapping.sourceToCanvas, transform)
    }

    func testPartiallyOffscreenCropClipsOnlyDestinationAndKeepsSourceOrigin() throws {
        let source = Size(width: 10, height: 8), canvas = Size(width: 8, height: 8)
        let crop = Rect(x: 1.5, y: 1.25, width: 6.25, height: 5.5)
        let transform = Affine(a: 1, b: 0, c: 0, d: 1, tx: -3, ty: 1)
        let mapping = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
                                                   rawCrop: crop, rawToCanvas: transform))
        assertRect(mapping.sourceCrop, Rect(x: 1.5, y: 1.25, width: 6.25, height: 5.5))
        assertRect(mapping.destinationClip, Rect(x: 0, y: 0.25, width: 4.75, height: 5.5))
        let actual = rawMap(mapping.sourceToCanvas, (mapping.sourceCrop.x, mapping.sourceCrop.y))
        XCTAssertEqual(actual.0, -1.5, accuracy: 1e-12) // crop wasn't rebased to zero
        XCTAssertEqual(actual.1, 0.25, accuracy: 1e-12)
    }

    func testTwoStackedRawRegionsShareExactlyOneOutputBoundary() throws {
        let source = Size(width: 100, height: 60), canvas = Size(width: 100, height: 60)
        let upper = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
            rawCrop: Rect(x: 0, y: 0, width: 100, height: 19), rawToCanvas: .identity))
        let lower = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
            rawCrop: Rect(x: 0, y: 19, width: 100, height: 41), rawToCanvas: .identity))
        assertRect(upper.destinationClip, Rect(x: 0, y: 41, width: 100, height: 19))
        assertRect(lower.destinationClip, Rect(x: 0, y: 0, width: 100, height: 41))
        XCTAssertEqual(lower.destinationClip.maxY, upper.destinationClip.y)
        XCTAssertEqual(upper.destinationClip.maxY, canvas.height)
    }

    func testArbitraryAffineUsesClippedBoundingBoxAndRejectsBBoxOnlyOverlap() throws {
        let source = Size(width: 4, height: 3), canvas = Size(width: 5, height: 4)
        let raw = Rect(x: 0, y: 0, width: 4, height: 3)
        let shear = Affine(a: 1, b: 0.4, c: 0.35, d: 1, tx: -0.5, ty: 0.3)
        let mapping = try XCTUnwrap(Bridge.mapping(sourceSize: source, canvasSize: canvas,
                                                   rawCrop: nil, rawToCanvas: shear))
        assertRect(mapping.destinationClip, referenceDestination(raw, transform: shear, canvas: canvas))
        for corner in rawCorners(raw) {
            let expected = rawMap(shear, corner)
            let result = rawMap(mapping.sourceToCanvas, (corner.0, source.height - corner.1))
            XCTAssertEqual(result.0, expected.0, accuracy: 1e-12)
            XCTAssertEqual(result.1, canvas.height - expected.1, accuracy: 1e-12)
        }
        // Both diamonds' bounding rectangles overlap the top-left canvas
        // corner. One polygon is wholly outside, the other only touches at a
        // single point; neither covers any real output area.
        let square = Size(width: 1, height: 1), target = Size(width: 10, height: 10)
        for shift in [-1.1, -1.0] {
            let diamond = Affine(a: 2, b: 2, c: -2, d: 2, tx: shift, ty: shift - 2)
            XCTAssertGreaterThan(referenceDestination(Rect(x: 0, y: 0, width: 1, height: 1),
                                                       transform: diamond, canvas: target).width, 0)
            XCTAssertNil(Bridge.mapping(sourceSize: square, canvasSize: target, rawCrop: nil, rawToCanvas: diamond))
        }
    }

    func testContainedFractionalEdgeCropRetainsDimensions() throws {
        let size = Size(width: 10, height: 8)
        let crop = Rect(x: 0.1, y: 0.2, width: 9.9, height: 7.8)
        let mapping = try XCTUnwrap(Bridge.mapping(sourceSize: size, canvasSize: size,
                                                   rawCrop: crop, rawToCanvas: .identity))
        assertRect(mapping.sourceCrop, Rect(x: 0.1, y: 0, width: 9.9, height: 7.8))
        assertRect(mapping.destinationClip, mapping.sourceCrop)
    }

    func testInvalidDegenerateNoncontainedAndOverflowGeometryRejected() {
        let valid = Size(width: 10, height: 8)
        for size in [Size(width: 0, height: 8), Size(width: 10, height: -1),
                     Size(width: .nan, height: 8), Size(width: 10, height: .infinity)] {
            XCTAssertNil(Bridge.mapping(sourceSize: size, canvasSize: valid, rawCrop: nil, rawToCanvas: .identity))
            XCTAssertNil(Bridge.mapping(sourceSize: valid, canvasSize: size, rawCrop: nil, rawToCanvas: .identity))
        }
        for rect in [Rect(x: -0.01, y: 0, width: 1, height: 1), Rect(x: 0, y: -0.01, width: 1, height: 1),
                     Rect(x: 9, y: 0, width: 1.01, height: 1), Rect(x: 0, y: 7, width: 1, height: 1.01),
                     Rect(x: 0, y: 0, width: -1, height: 1), Rect(x: 0, y: 0, width: 1, height: 0),
                     Rect(x: .infinity, y: 0, width: 1, height: 1), Rect(x: 0, y: 0, width: .nan, height: 1)] {
            XCTAssertNil(Bridge.mapping(sourceSize: valid, canvasSize: valid, rawCrop: rect, rawToCanvas: .identity))
        }
        for transform in [Affine(a: 1, b: 1, c: 1, d: 1, tx: 0, ty: 0),
                          Affine(a: 1, b: 0, c: 0, d: 1, tx: 10, ty: 0),
                          Affine(a: .nan, b: 0, c: 0, d: 1, tx: 0, ty: 0),
                          Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: .infinity),
                          Affine(a: 1, b: 0, c: .greatestFiniteMagnitude, d: 1, tx: 0, ty: 0),
                          Affine(a: .greatestFiniteMagnitude, b: 0, c: 0, d: .greatestFiniteMagnitude, tx: 0, ty: 0)] {
            XCTAssertNil(Bridge.mapping(sourceSize: valid, canvasSize: valid, rawCrop: nil, rawToCanvas: transform))
        }
    }
}
