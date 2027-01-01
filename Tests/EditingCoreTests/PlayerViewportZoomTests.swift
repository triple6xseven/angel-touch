import XCTest
@testable import EditingCore

final class PlayerViewportZoomTests: XCTestCase {
    let media = CGSize(width: 1920, height: 1080)
    let landscape = CGSize(width: 844, height: 390)
    let portrait = CGSize(width: 390, height: 844)

    func testRotationAndTransientResizeRetainInspectedPoint() {
        let saved = PlayerViewportZoom(scale: 2, focusX: 0.5, focusY: 0.30)
        // The formerly used in-place clamp loses the inspected point.
        var old = saved
        old.clamp(media: media, viewport: portrait)
        old.clamp(media: media, viewport: landscape)
        XCTAssertEqual(old.focusY, 0.5)
        let centered = saved.displayed(media: media, viewport: portrait)
        XCTAssertEqual(centered.focusY, 0.5)
        XCTAssertEqual(centered.offset(media: media, viewport: portrait).height, 0)
        XCTAssertEqual(saved.displayed(media: media, viewport: landscape), saved)
        XCTAssertEqual(saved.displayed(media: media, viewport: .zero).focusY, 0.5)
        XCTAssertEqual(saved.displayed(media: media, viewport: landscape).offset(media: media, viewport: landscape).height, 156, accuracy: 1e-8)
    }

    func testExplicitGesturesBeginAtDisplayedPoint() {
        let saved = PlayerViewportZoom(scale: 2, focusX: 0.5, focusY: 0.30)
        let visible = saved.displayed(media: media, viewport: portrait)
        var pan = saved
        pan.pan(from: visible, translation: CGSize(width: -24, height: 0), media: media, viewport: portrait)
        XCTAssertGreaterThan(pan.focusX, visible.focusX)
        XCTAssertEqual(pan.focusY, visible.focusY)
        var pinch = saved
        pinch.magnify(from: visible, by: 3, anchor: CGPoint(x: 0.5, y: 0.5), media: media, viewport: portrait)
        XCTAssertEqual(pinch.scale, 6)
        XCTAssertEqual(pinch.focusY, 0.5)
        XCTAssertEqual(PlayerViewportZoom().displayed(media: media, viewport: landscape), PlayerViewportZoom())
    }
    func testPhotoHitMappingRejectsLetterboxAndPreservesPinchAnchor() throws {
        let photo=CGSize(width:400,height:200), canvas=CGSize(width:300,height:500)
        let fit=PlayerViewportZoom()
        XCTAssertEqual(fit.imageRect(media:photo,viewport:canvas),CGRect(x:0,y:175,width:300,height:150))
        XCTAssertNil(fit.normalizedImagePoint(at:CGPoint(x:150,y:50),media:photo,viewport:canvas))
        XCTAssertNil(fit.normalizedImagePoint(at:CGPoint(x:-1,y:250),media:photo,viewport:canvas))
        let point=CGPoint(x:90,y:250)
        let before=try XCTUnwrap(fit.normalizedImagePoint(at:point,media:photo,viewport:canvas))
        var enlarged=fit
        enlarged.magnify(from:fit,by:2,anchor:CGPoint(x:point.x/canvas.width,y:point.y/canvas.height),
                         media:photo,viewport:canvas)
        let after=try XCTUnwrap(enlarged.normalizedImagePoint(at:point,media:photo,viewport:canvas))
        XCTAssertEqual(before.x,after.x,accuracy:1e-10)
        XCTAssertEqual(before.y,after.y,accuracy:1e-10)
        XCTAssertNil(enlarged.normalizedImagePoint(at:CGPoint(x:150,y:50),media:photo,viewport:canvas))
        let saved=enlarged
        _=enlarged.imageRect(media:photo,viewport:CGSize(width:500,height:300))
        XCTAssertEqual(enlarged,saved)
        XCTAssertEqual(enlarged.imageRect(media:photo,viewport:.zero),.zero)
    }
}
