// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PhotoEditTests: XCTestCase {
    func testOriginalAndAspectCrops() {
        var edit = PhotoEdit()
        XCTAssertEqual(edit.cropRect(width: 1920, height: 1080), PixelRect(x: 0, y: 0, width: 1920, height: 1080))
        edit.crop = .portrait
        XCTAssertEqual(edit.cropRect(width: 1920, height: 1080), PixelRect(x: 528, y: 0, width: 864, height: 1080))
        edit.quarterTurns = 1
        edit.crop = .story
        XCTAssertEqual(edit.cropRect(width: 1920, height: 1080), PixelRect(x: 0, y: 0, width: 1080, height: 1920))
        edit.crop = .wide
        edit.offsetY = 1
        XCTAssertEqual(edit.cropRect(width: 1920, height: 1080), PixelRect(x: 0, y: 1312, width: 1080, height: 608))
    }

    func testPanFollowsFingerAndClampsWithoutBlankMargins() {
        var edit = PhotoEdit()
        edit.crop = .square
        edit.pan(x: 0.25, y: -1, width: 1600, height: 800)
        XCTAssertEqual(edit.cropRect(width: 1600, height: 800), PixelRect(x: 200, y: 0, width: 800, height: 800))
        XCTAssertEqual(edit.offsetY, 0)
        edit.zoom = 2
        edit.pan(x: -10, y: 10, width: 1600, height: 800)
        XCTAssertEqual(edit.cropRect(width: 1600, height: 800), PixelRect(x: 1200, y: 0, width: 400, height: 400))
        let previous = edit
        edit.pan(x: .infinity, y: -1, width: 1600, height: 800)
        XCTAssertEqual(edit, previous)
    }

    func testMagnetTapFollowsRotationMirrorCropAndZoom() throws {
        var edit = PhotoEdit()
        edit.quarterTurns = 1
        edit.mirrored = true
        edit.crop = .square
        edit.zoom = 2
        edit.offsetX = -1
        edit.offsetY = 1
        // Rotation followed by horizontal mirror transposes the source.
        // The bottom-left 400px square maps to the top-right of the original.
        for scale in [1, 4] {
            let point = try XCTUnwrap(edit.sourcePoint(x: 0.5, y: 0.25, width: 1600 * scale, height: 800 * scale))
            XCTAssertEqual(point.x, 1300.0 / 1600, accuracy: 1e-12)
            XCTAssertEqual(point.y, 0.25, accuracy: 1e-12)
        }
    }

    func testMagnetHitTestingAllOrientations() throws {
        var edit = PhotoEdit()
        for turns in -4...3 {
            edit.quarterTurns = turns
            for mirror in [false, true] {
                edit.mirrored = mirror
                // Forward-map one off-center subject and recover its source coordinates.
                var (x, y) = (0.25, 0.875)
                for _ in 0..<((turns + 4) % 4) { (x, y) = (1 - y, x) }
                let point = try XCTUnwrap(edit.sourcePoint(x: mirror ? 1 - x : x, y: y, width: 152, height: 408))
                XCTAssertEqual(point.x, 0.25)
                XCTAssertEqual(point.y, 0.875)
            }
        }
        XCTAssertNil(edit.sourcePoint(x: -0.01, y: 0.5, width: 800, height: 600))
        XCTAssertNil(edit.sourcePoint(x: 0.5, y: .nan, width: 800, height: 600))
    }

    func testSmallImagesAndInvalidScalars() {
        var edit = PhotoEdit()
        edit.quarterTurns = .min
        edit.exposure = .nan
        edit.vignette = .infinity
        edit.zoom = -.infinity
        XCTAssertEqual(edit.normalized, PhotoEdit())
        edit.zoom = 60
        edit.offsetY = 99
        edit.saturation = -4
        edit.edge = 3
        XCTAssertEqual(edit.normalized.zoom, 4)
        XCTAssertEqual(edit.normalized.saturation, -1)
        XCTAssertEqual(edit.normalized.edge, 1)
        XCTAssertEqual(edit.cropRect(width: 1, height: 20), PixelRect(x: 0, y: 15, width: 1, height: 5))
        XCTAssertNil(edit.cropRect(width: .max, height: .max))
        XCTAssertNil(edit.cropRect(width: 0, height: 1))
    }
}
