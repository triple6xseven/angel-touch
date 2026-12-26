import XCTest
@testable import EditingCore

final class CompositionGeometryTests: XCTestCase {
    let source = EditingSize(width: 1920, height: 1080)!
    let portrait = EditingSize(width: 1080, height: 1920)!
    let fullFrame = CanvasFrame(x: 0, y: 0, width: 1, height: 1)!

    func testPortraitFillCropsCenterNotHeight() throws {
        let map = try XCTUnwrap(CompositionGeometry.place(
            source: .full, sourceSize: source, destination: fullFrame, canvasSize: portrait))
        XCTAssertEqual(map.destination, .full)
        XCTAssertEqual(map.source.width, 81.0 / 256, accuracy: 1e-12)
        XCTAssertEqual(map.source.x + map.source.width / 2, 0.5, accuracy: 1e-12)
        XCTAssertEqual(map.source.height, 1)
    }

    func testPortraitFitKeepsEntireWideImageAndCentersLetterbox() throws {
        let map = try XCTUnwrap(CompositionGeometry.place(
            source: .full, sourceSize: source, destination: fullFrame, canvasSize: portrait, mode: .fit))
        XCTAssertEqual(map.source, .full)
        XCTAssertEqual(map.destination.height, 81.0 / 256, accuracy: 1e-12)
        XCTAssertEqual(map.destination.y + map.destination.height / 2, 0.5, accuracy: 1e-12)
    }

    func testPartialClipRemovesOppositeSourceEdgeWhenMirrored() throws {
        let frame = try XCTUnwrap(CanvasFrame(x: -0.25, y: 0, width: 1, height: 1))
        let plain = try XCTUnwrap(CompositionGeometry.place(
            source: .full, sourceSize: source, destination: frame, canvasSize: source))
        let mirror = try XCTUnwrap(CompositionGeometry.place(
            source: .full, sourceSize: source, destination: frame, canvasSize: source, mirrored: true))
        XCTAssertEqual(plain.destination, mirror.destination)
        XCTAssertEqual(plain.destination.width, 0.75)
        XCTAssertEqual(plain.source.x, 0.25)
        XCTAssertEqual(mirror.source.x, 0)
        XCTAssertEqual(mirror.source.width, 0.75)
        XCTAssertTrue(mirror.mirrored)
    }

    func testFarEdgesOfLetterboxedVisibleRegionClipWithoutStretching() throws {
        let square = EditingSize(width: 100, height: 100)!
        let frame = try XCTUnwrap(CanvasFrame(x: 0.5, y: 0.5, width: 1, height: 1))
        let map = try XCTUnwrap(CompositionGeometry.place(
            source: .full, sourceSize: source, destination: frame, canvasSize: square, mode: .fit))
        XCTAssertEqual(map.source.width, 0.5, accuracy: 1e-12)
        XCTAssertEqual(map.source.height, 0.5, accuracy: 1e-12)
        XCTAssertEqual(map.destination.y, 0.5 + (1 - 9.0 / 16) / 2, accuracy: 1e-12)
        XCTAssertEqual(map.destination.y + map.destination.height, 1, accuracy: 1e-12)
    }

    func testSameMediaRegionsStackWithNoSeam() throws {
        let face = try XCTUnwrap(UnitRegion(x: 0.75, y: 0.75, width: 0.25, height: 0.25))
        let layers = try XCTUnwrap(CompositionGeometry.portraitStack(webcam: face, cameraFraction: 0.25))
        XCTAssertEqual(layers.count, 2)
        XCTAssertEqual(layers[0].role, .webcam)
        XCTAssertEqual(layers[1].role, .gameplay)
        XCTAssertEqual(layers[0].source, face)
        XCTAssertEqual(layers[1].source, .full)
        XCTAssertEqual(layers[0].destination.y + layers[0].destination.height, layers[1].destination.y)
        XCTAssertEqual(layers[1].destination.y + layers[1].destination.height, 1)
        let map = try XCTUnwrap(CompositionGeometry.place(
            source: face, sourceSize: source, destination: layers[0].destination, canvasSize: portrait))
        XCTAssertGreaterThanOrEqual(map.source.x, face.x)
        XCTAssertLessThanOrEqual(map.source.x + map.source.width, face.x + face.width)
    }

    func testInvalidDegenerateGeometryAndOffscreenLayerFailClosed() throws {
        XCTAssertNil(EditingSize(width: 0, height: 1))
        XCTAssertNil(UnitRegion(x: 0.75, y: 0, width: 0.5, height: 1))
        XCTAssertNil(UnitRegion(x: 0, y: 0, width: .nan, height: 1))
        XCTAssertNil(CanvasFrame(x: .infinity, y: 0, width: 1, height: 1))
        XCTAssertNil(CompositionGeometry.portraitStack(webcam: .full, cameraFraction: 1))
        XCTAssertNil(CompositionGeometry.portraitStack(webcam: .full, cameraFraction: .nan))
        let off = try XCTUnwrap(CanvasFrame(x: 1.1, y: 0, width: 1, height: 1))
        XCTAssertNil(CompositionGeometry.place(source: .full, sourceSize: source, destination: off, canvasSize: source))
    }

    func testKeyLeavesSkinBlackWhiteAndCyanAlone() throws {
        let key = ChromaKeySettings.standard
        for (r, g, b) in [(0.8, 0.6, 0.45), (0, 0, 0), (1, 1, 1), (0, 0.9, 0.9), (0, 0.04, 0)] {
            let a = try XCTUnwrap(key.outputAlpha(red: r, green: g, blue: b, alpha: 0.7))
            XCTAssertEqual(a, 0.7, accuracy: 1e-12)
        }
        XCTAssertEqual(try XCTUnwrap(key.outputAlpha(red: 0, green: 1, blue: 0)), 0)
        let edge = try XCTUnwrap(key.outputAlpha(red: 0.5, green: 0.72, blue: 0.49, alpha: 0.6))
        XCTAssertEqual(edge, 0.3, accuracy: 1e-12)
    }

    func testChromaSettingsRejectUnsafeThresholdsAndNonfiniteChannels() {
        XCTAssertNil(ChromaKeySettings(lowDominance: 0.5, highDominance: 0.5, shadowFloor: 0))
        XCTAssertNil(ChromaKeySettings(lowDominance: .nan, highDominance: 0.5, shadowFloor: 0))
        XCTAssertNil(ChromaKeySettings(lowDominance: 0.1, highDominance: 0.5, shadowFloor: 1))
        XCTAssertNil(ChromaKeySettings.standard.outputAlpha(red: .nan, green: 0, blue: 0))
        XCTAssertNil(ChromaKeySettings.standard.outputAlpha(red: 2, green: 0, blue: 0))
    }
}
