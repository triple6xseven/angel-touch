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
    func testFreeCornerMovesIndependentlyAtPreviewAndExportResolution() throws {
        var edit = PhotoEdit()
        edit.adjustCrop(.topLeft, dx: 0.25, dy: 1.0 / 6, width: 400, height: 300)
        XCTAssertEqual(edit.crop, .free)
        XCTAssertEqual(edit.cropRect(width: 400, height: 300), PixelRect(x: 100, y: 50, width: 300, height: 250))
        XCTAssertEqual(edit.cropRect(width: 1600, height: 1200), PixelRect(x: 400, y: 200, width: 1200, height: 1000))
        edit.rotateCropClockwise()
        XCTAssertEqual(edit.cropRect(width: 400, height: 300), PixelRect(x: 0, y: 100, width: 250, height: 300))
        edit.flipCropHorizontally()
        XCTAssertEqual(edit.cropRect(width: 400, height: 300), PixelRect(x: 50, y: 100, width: 250, height: 300))
        let p = try XCTUnwrap(edit.sourcePoint(x: 0, y: 0, width: 400, height: 300))
        XCTAssertEqual(p.x, 0.25, accuracy: 1e-12)
        XCTAssertEqual(p.y, 1.0 / 6, accuracy: 1e-12)
    }

    func testFreeCropClampsPreservesOppositeEdgesAndTranslates() throws {
        for handle in PhotoEdit.CropHandle.allCases where handle != .move {
            var edit = PhotoEdit()
            edit.adjustCrop(handle, dx: 10, dy: -10, width: 400, height: 300)
            let r = try XCTUnwrap(edit.cropRect(width: 400, height: 300))
            XCTAssertGreaterThanOrEqual(r.width, 1)
            XCTAssertGreaterThanOrEqual(r.height, 1)
            XCTAssertGreaterThanOrEqual(r.x, 0); XCTAssertGreaterThanOrEqual(r.y, 0)
            XCTAssertLessThanOrEqual(r.x + r.width, 400); XCTAssertLessThanOrEqual(r.y + r.height, 300)
            switch handle {
            case .topLeft: XCTAssertEqual(r.x + r.width, 400); XCTAssertEqual(r.y + r.height, 300)
            case .topRight: XCTAssertEqual(r.x, 0); XCTAssertEqual(r.y + r.height, 300)
            case .bottomLeft: XCTAssertEqual(r.x + r.width, 400); XCTAssertEqual(r.y, 0)
            case .bottomRight: XCTAssertEqual(r.x, 0); XCTAssertEqual(r.y, 0)
            case .move: XCTFail("Unexpected move")
            }
        }
        var edit = PhotoEdit()
        edit.adjustCrop(.bottomRight, dx: -0.5, dy: -0.5, width: 400, height: 300)
        edit.adjustCrop(.move, dx: 2, dy: 2, width: 400, height: 300)
        XCTAssertEqual(edit.cropRect(width: 400, height: 300), PixelRect(x: 200, y: 150, width: 200, height: 150))
        let prior = edit
        edit.adjustCrop(.topLeft, dx: .nan, dy: 0.1, width: 400, height: 300)
        XCTAssertEqual(edit, prior)
        edit.crop = .square
        XCTAssertNil(edit.normalized.freeCrop)
        XCTAssertEqual(edit.cropRect(width: 400, height: 300), PixelRect(x: 50, y: 0, width: 300, height: 300))
    }
    func testFreeCropHalfPixelTieReflectsCanonicalIntegerEdges() throws {
        var edit = PhotoEdit()
        edit.setFreeCrop(displayRegion: try XCTUnwrap(UnitRegion(x: 0.125, y: 0, width: 0.5, height: 1)))
        XCTAssertEqual(edit.cropRect(width: 4, height: 4), PixelRect(x: 1, y: 0, width: 2, height: 4))
        edit.flipCropHorizontally()
        XCTAssertEqual(edit.cropRect(width: 4, height: 4), PixelRect(x: 1, y: 0, width: 2, height: 4))
    }
}


extension PhotoEditTests {
    func testBackgroundBlurStrengthNormalizedAndRetained() {
        var edit=PhotoEdit()
        XCTAssertEqual(edit.normalized.backdropBlur,0.5)
        edit.backdrop = .blur
        for (requested,expected) in [(-1.0,0.0),(0.0,0.0),(0.27,0.27),(1.0,1.0),(2.0,1.0),(Double.nan,0.5)] {
            edit.backdropBlur=requested
            XCTAssertEqual(edit.normalized.backdropBlur,expected)
            XCTAssertEqual(edit.normalized.backdrop,.blur)
        }
    }
}


extension PhotoEditTests {
    func testDetectedUprightCropSurvivesAllDisplayOrientations() throws {
        let region=try XCTUnwrap(UnitRegion(x:0.1,y:0.05,width:0.8,height:0.75))
        for turns in 0...3 {
            for mirror in [false,true] {
                var edit=PhotoEdit(); edit.quarterTurns=turns; edit.mirrored=mirror
                edit.zoom=2; edit.offsetX=0.4; edit.offsetY = -0.5
                edit.setUprightFreeCrop(region)
                XCTAssertEqual(edit.freeCrop,region); XCTAssertEqual(edit.crop,.free)
                XCTAssertEqual(edit.zoom,1); XCTAssertEqual(edit.offsetX,0); XCTAssertEqual(edit.offsetY,0)
                let rect=try XCTUnwrap(edit.cropRect(width:400,height:200))
                XCTAssertEqual(rect.width,turns.isMultiple(of:2) ? 320 : 150)
                XCTAssertEqual(rect.height,turns.isMultiple(of:2) ? 150 : 320)
                let center=try XCTUnwrap(edit.sourcePoint(x:0.5,y:0.5,width:400,height:200))
                XCTAssertEqual(center.x,0.5,accuracy:0.003)
                XCTAssertEqual(center.y,0.425,accuracy:0.003)
            }
        }
    }
}

extension PhotoEditTests {
    func testManualBorderGuideSnapsOnlyDraggedEdgeAndCanRelease() throws {
        let target=try XCTUnwrap(UnitRegion(x:0,y:0.25,width:1,height:0.75))
        let drag=PhotoEdit.CropContactDelta(handle:.topLeft,dx:0,dy:0.24)
        var edit=PhotoEdit()
        edit.adjustCrop(contacts:[drag],width:400,height:800)
        edit.snapCrop(contacts:[drag],width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
        XCTAssertEqual(edit.cropRect(width:400,height:800),PixelRect(x:0,y:200,width:400,height:600))
        let far=PhotoEdit.CropContactDelta(handle:.topLeft,dx:0,dy:0.31)
        edit=PhotoEdit();edit.adjustCrop(contacts:[far],width:400,height:800)
        edit.snapCrop(contacts:[far],width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
        XCTAssertEqual(edit.cropRect(width:400,height:800)?.y,248)
        let untouched=try XCTUnwrap(UnitRegion(x:0.015,y:0.24,width:0.96,height:0.7))
        edit.setUprightFreeCrop(untouched)
        edit.snapCrop(contacts:[drag],width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
        let snapped=try XCTUnwrap(edit.freeCrop)
        XCTAssertEqual(snapped.x,untouched.x,accuracy:1e-12)
        XCTAssertEqual(snapped.y,0.25,accuracy:1e-12)
        XCTAssertEqual(snapped.x+snapped.width,untouched.x+untouched.width,accuracy:1e-12)
        XCTAssertEqual(snapped.y+snapped.height,untouched.y+untouched.height,accuracy:1e-12)
    }

    func testManualBorderGuideIgnoresCancelledAndInvalidContacts() throws {
        let target=try XCTUnwrap(UnitRegion(x:0,y:0.25,width:1,height:0.75))
        var baseline=PhotoEdit()
        baseline.setUprightFreeCrop(try XCTUnwrap(UnitRegion(x:0.2,y:0.24,width:0.6,height:0.66)))
        let expected=baseline.cropRect(width:400,height:800)
        let up=PhotoEdit.CropContactDelta(handle:.topLeft,dx:0,dy:-0.03)
        let down=PhotoEdit.CropContactDelta(handle:.topRight,dx:0,dy:0.03)
        let bad=PhotoEdit.CropContactDelta(handle:.topLeft,dx:.nan,dy:0.01)
        for contacts in [[up,down],[down,up],[up,up],[bad]] {
            var edit=baseline
            edit.adjustCrop(contacts:contacts,width:400,height:800)
            XCTAssertEqual(edit.cropRect(width:400,height:800),expected)
            edit.snapCrop(contacts:contacts,width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
            XCTAssertEqual(edit.cropRect(width:400,height:800),expected)
        }
        // Both valid contacts moving the same edge still attract the guide.
        let a=PhotoEdit.CropContactDelta(handle:.topLeft,dx:0,dy:0.005)
        let b=PhotoEdit.CropContactDelta(handle:.topRight,dx:0,dy:0.005)
        baseline.adjustCrop(contacts:[a,b],width:400,height:800)
        baseline.snapCrop(contacts:[a,b],width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
        XCTAssertEqual(baseline.cropRect(width:400,height:800)?.y,200)
    }

    func testManualBorderGuideFollowsRotationAndMirror() throws {
        let target=try XCTUnwrap(UnitRegion(x:0,y:0.25,width:1,height:0.75))
        for turns in 0..<4 { for mirrored in [false,true] {
            var edit=PhotoEdit(); edit.quarterTurns=turns;edit.mirrored=mirrored
            var exact=edit;exact.setUprightFreeCrop(target)
            let region=try XCTUnwrap(exact.cropRegion(width:400,height:800))
            // Perturb exactly the interior guide edge, leave the other
            // boundaries at the full image and choose corresponding contact.
            let left=region.x>0,top=region.y>0
            let right=region.x+region.width<0.999,bottom=region.y+region.height<0.999
            let l=left ? region.x-0.01 : region.x
            let t=top ? region.y-0.01 : region.y
            let r=region.x+region.width+(right ? 0.01 : 0)
            let b=region.y+region.height+(bottom ? 0.01 : 0)
            edit.setFreeCrop(displayRegion:try XCTUnwrap(UnitRegion(x:l,y:t,width:r-l,height:b-t)))
            let handle:PhotoEdit.CropHandle = right || bottom ? .bottomRight : .topLeft
            let contact=PhotoEdit.CropContactDelta(handle:handle,dx:left || right ? 0.01 : 0,dy:top || bottom ? 0.01 : 0)
            edit.snapCrop(contacts:[contact],width:400,height:800,detected:target,toleranceX:0.02,toleranceY:0.02)
            XCTAssertEqual(edit.cropRect(width:400,height:800),exact.cropRect(width:400,height:800))
        }}
    }
}
