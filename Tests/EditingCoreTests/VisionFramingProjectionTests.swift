// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionFramingProjectionTests: XCTestCase {
    func testSingleCropKeepsExistingCanvasAndEntireSelectedRegion() throws {
        let landscape = try XCTUnwrap(CanvasResolution(width: 1920, height: 1080))
        let square = try XCTUnwrap(CanvasResolution(width: 1080, height: 1080))
        let crop = try XCTUnwrap(UnitRegion(x: 0.25, y: 0, width: 0.5, height: 1))
        let draft = try XCTUnwrap(ClipVisualLayout(primary: crop))
        let source = try XCTUnwrap(EditingSize(width: 512, height: 288))
        XCTAssertEqual(VisionFramingProjection.canvas(current: landscape, existing: nil, draft: draft), landscape)
        XCTAssertEqual(VisionFramingProjection.canvas(current: square, existing: nil, draft: draft), square)
        let placed = try XCTUnwrap(VisionFramingProjection.placements(layout: draft,
            sampleSize: source, canvas: landscape)).first!
        XCTAssertEqual(placed.source, crop)
        XCTAssertEqual(placed.destination.x, 0.25, accuracy: 1e-10)
        XCTAssertEqual(placed.destination.width, 0.5, accuracy: 1e-10)
        XCTAssertEqual(placed.destination.height, 1, accuracy: 1e-10)
    }

    func testPortraitSingleCropLetterboxesRatherThanLosingSourceEdges() throws {
        let portrait = try XCTUnwrap(CanvasResolution(width: 1080, height: 1920))
        let full = try XCTUnwrap(ClipVisualLayout())
        let source = try XCTUnwrap(EditingSize(width: 512, height: 288))
        let layers = try XCTUnwrap(VisionFramingProjection.placements(layout: full, sampleSize: source, canvas: portrait))
        XCTAssertEqual(layers.count, 1)
        XCTAssertEqual(layers[0].source, .full)
        XCTAssertEqual(layers[0].destination.width, 1, accuracy: 1e-10)
        XCTAssertEqual(layers[0].destination.height, 81.0 / 256, accuracy: 1e-10)
        XCTAssertEqual(layers[0].destination.y, (1 - 81.0 / 256) / 2, accuracy: 1e-10)
    }

    func testOnlyNewMultiViewChangesCanvasAndSharedBoundaryIsQuantized() throws {
        let landscape = try XCTUnwrap(CanvasResolution(width: 1920, height: 1080))
        let square = try XCTUnwrap(CanvasResolution(width: 1080, height: 1080))
        let portrait = try XCTUnwrap(CanvasResolution(width: 1080, height: 1920))
        let dual = try XCTUnwrap(ClipVisualLayout(webcam: .full, cameraFraction: 0.3333))
        let single = try XCTUnwrap(ClipVisualLayout())
        let source = try XCTUnwrap(EditingSize(width: 512, height: 288))
        XCTAssertEqual(VisionFramingProjection.canvas(current: landscape, existing: nil, draft: dual), portrait)
        XCTAssertEqual(VisionFramingProjection.canvas(current: square, existing: dual, draft: dual), square)
        XCTAssertEqual(VisionFramingProjection.canvas(current: square, existing: dual, draft: single), square)
        let layers = try XCTUnwrap(VisionFramingProjection.placements(layout: dual, sampleSize: source, canvas: portrait))
        XCTAssertEqual(layers.count, 2)
        XCTAssertEqual(layers[0].destination.height * 1920, 640, accuracy: 1e-9)
        XCTAssertEqual(layers[1].destination.y * 1920, 640, accuracy: 1e-9)
        XCTAssertEqual((layers[1].destination.y + layers[1].destination.height) * 1920, 1920, accuracy: 1e-9)
        XCTAssertLessThan(layers[0].source.width, 1)
        XCTAssertLessThan(layers[1].source.width, 1)
    }

    func testEnteringStackPreservesExistingPortraitResolution() throws {
        let portrait = try XCTUnwrap(CanvasResolution(width: 720, height: 1280))
        let dual = try XCTUnwrap(ClipVisualLayout(webcam: .full))
        XCTAssertEqual(VisionFramingProjection.canvas(current: portrait, existing: nil, draft: dual), portrait)
    }

    func testFourZoneProjectionUsesCanonicalOddWidthGridAndSourceOrder() throws {
        let canvas = try XCTUnwrap(CanvasResolution(width: 320, height: 320))
        let size = try XCTUnwrap(EditingSize(width: 512, height: 288))
        let output = try XCTUnwrap(EditingSize(width: 320, height: 320))
        let left = try XCTUnwrap(UnitRegion(x: 0, y: 0, width: 0.25, height: 1))
        let middle = try XCTUnwrap(UnitRegion(x: 0.25, y: 0, width: 0.25, height: 1))
        let right = try XCTUnwrap(UnitRegion(x: 0.75, y: 0, width: 0.25, height: 1))
        let quad = try XCTUnwrap(ClipVisualLayout(primary: .full, webcam: left,
            cameraFraction: 0.5, extraWindows: [middle, right]))
        let moved = try XCTUnwrap(quad.movingUpperWindow(from: 2, to: 0))
        for draft in [quad, moved] {
            let layout = try XCTUnwrap(CompositionGeometry.stackedViews(layout: draft, canvasSize: output))
            let expected = try layout.map { layer in
                try XCTUnwrap(CompositionGeometry.place(source: layer.source, sourceSize: size,
                    destination: layer.destination, canvasSize: output, mode: .fill))
            }
            let actual = try XCTUnwrap(VisionFramingProjection.placements(layout: draft,
                sampleSize: size, canvas: canvas))
            XCTAssertEqual(actual, expected)
            XCTAssertEqual(actual.count, 4)
            guard actual.count == 4 else { continue }
            for (index, width) in [107,107,106].enumerated() {
                XCTAssertEqual(actual[index].destination.width * 320, Double(width), accuracy: 1e-8)
            }
            XCTAssertEqual(actual[1].destination.x * 320, 107, accuracy: 1e-8)
            XCTAssertEqual(actual[2].destination.x * 320, 214, accuracy: 1e-8)
            XCTAssertEqual(actual[3].destination.y * 320, 160, accuracy: 1e-8)
        }
    }

    func testThreeUpperWindowsCannotFitTwoPixelCanvas() throws {
        let tiny = try XCTUnwrap(CanvasResolution(width: 2, height: 2))
        let source = try XCTUnwrap(EditingSize(width: 512, height: 288))
        let layout = try XCTUnwrap(ClipVisualLayout(webcam: .full, cameraFraction: 0.5,
            extraWindows: [.full, .full]))
        XCTAssertNil(VisionFramingProjection.placements(layout: layout, sampleSize: source, canvas: tiny))
    }

    func testUnrepresentableTinyDualBoundaryDoesNotShowMadeUpPlacement() throws {
        let canvas = try XCTUnwrap(CanvasResolution(width: 2, height: 2))
        let dual = try XCTUnwrap(ClipVisualLayout(webcam: .full, cameraFraction: 0.01))
        let source = try XCTUnwrap(EditingSize(width: 512, height: 288))
        XCTAssertNil(VisionFramingProjection.placements(layout: dual, sampleSize: source, canvas: canvas))
    }
}
