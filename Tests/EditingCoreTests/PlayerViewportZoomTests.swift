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
}
