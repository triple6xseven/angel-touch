import XCTest
@testable import EditingCore

final class FloatingInspectorLayoutTests: XCTestCase {
    private func check(_ layout: FloatingInspectorLayout, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(layout.x, FloatingInspectorLayout.margin - 1e-8, file: file, line: line)
        XCTAssertGreaterThanOrEqual(layout.y, FloatingInspectorLayout.margin - 1e-8, file: file, line: line)
        XCTAssertGreaterThanOrEqual(layout.width, FloatingInspectorLayout.minimumWidth - 1e-8, file: file, line: line)
        XCTAssertGreaterThanOrEqual(layout.height, FloatingInspectorLayout.minimumHeight - 1e-8, file: file, line: line)
        XCTAssertLessThanOrEqual(layout.x + layout.width, layout.containerWidth - FloatingInspectorLayout.margin + 1e-8, file: file, line: line)
        XCTAssertLessThanOrEqual(layout.y + layout.height, layout.containerHeight - FloatingInspectorLayout.margin + 1e-8, file: file, line: line)
    }

    func testBoundsWithCorruptPreferencesAndExtremeDrags() throws {
        for w in [252.0, 560, 760, 808, 896, 1366] {
            for h in [168.0, 210, 280, 320, 414, 768] {
                for fraction in [-1.0, 0, 0.35, 0.8, 2, .nan, .infinity] {
                    let layout = try XCTUnwrap(FloatingInspectorLayout(containerWidth: w, containerHeight: h, horizontal: fraction, vertical: fraction, widthFraction: fraction, heightFraction: fraction))
                    check(layout)
                    for dx in [-10000.0, -30, 0, 30, 10000, .nan, .infinity] {
                        for dy in [-10000.0, 0, 10000] {
                            check(layout.moved(dx: dx, dy: dy, snap: true))
                            check(layout.resized(dx: dx, dy: dy))
                        }
                    }
                }
            }
        }
        XCTAssertNil(FloatingInspectorLayout(containerWidth: 251, containerHeight: 400, horizontal: 0, vertical: 0, widthFraction: 1, heightFraction: 1))
        XCTAssertNil(FloatingInspectorLayout(containerWidth: 808, containerHeight: 167, horizontal: 0, vertical: 0, widthFraction: 1, heightFraction: 1))
    }

    func testSnapAndAnchoredResize() throws {
        let start = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 808, containerHeight: 300, horizontal: 0.5, vertical: 0.5, widthFraction: 0.4, heightFraction: 0.65))
        let moved = start.moved(dx: 10000, dy: -10000, snap: true)
        XCTAssertEqual(moved.x + moved.width, 802, accuracy: 1e-8)
        XCTAssertEqual(moved.y, 6, accuracy: 1e-8)
        let near = start.moved(dx: 12 - start.x, dy: 20 - start.y, snap: true)
        XCTAssertEqual(near.x, 6)
        XCTAssertEqual(near.y, 6)
        let resized = start.resized(dx: 30, dy: 20)
        XCTAssertEqual(resized.x, start.x)
        XCTAssertEqual(resized.y, start.y)
        XCTAssertGreaterThan(resized.width, start.width)
        XCTAssertGreaterThan(resized.height, start.height)
    }

    func testRoundTripAndTemporaryNarrowClamp() throws {
        let start = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 808, containerHeight: 300, horizontal: 0.7, vertical: 0.4, widthFraction: 0.4, heightFraction: 0.7))
        let next = start.moved(dx: -60, dy: 4).resized(dx: 10, dy: 10)
        let restored = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 808, containerHeight: 300, horizontal: next.horizontal, vertical: next.vertical, widthFraction: next.widthFraction, heightFraction: next.heightFraction))
        XCTAssertEqual(restored.x, next.x, accuracy: 1e-8)
        XCTAssertEqual(restored.y, next.y, accuracy: 1e-8)
        XCTAssertEqual(restored.width, next.width, accuracy: 1e-8)
        XCTAssertEqual(restored.height, next.height, accuracy: 1e-8)
        check(try XCTUnwrap(FloatingInspectorLayout(containerWidth: 252, containerHeight: 168, horizontal: next.horizontal, vertical: next.vertical, widthFraction: next.widthFraction, heightFraction: next.heightFraction)))
        XCTAssertEqual(try XCTUnwrap(FloatingInspectorLayout(containerWidth: 808, containerHeight: 300, horizontal: next.horizontal, vertical: next.vertical, widthFraction: next.widthFraction, heightFraction: next.heightFraction)), restored)
    }

    func testPersistenceUsesOnlyTouchedAxesAndRejectsStaleWorkspace() throws {
        let saved = FloatingInspectorPlacement(horizontal: 0.4, vertical: 0.9,
                                               widthFraction: 0.5, heightFraction: 0.8)
        let narrow = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 400, containerHeight: 168,
            horizontal: saved.horizontal, vertical: saved.vertical,
            widthFraction: saved.widthFraction, heightFraction: saved.heightFraction))
        XCTAssertEqual(narrow.width, 240)
        XCTAssertEqual(narrow.height, 156)
        XCTAssertEqual(saved.committing(from: narrow, to: narrow), saved)
        let moved = narrow.moved(dx: 20, dy: 80)
        let next = saved.committing(from: narrow, to: moved)
        XCTAssertEqual(next.widthFraction, 0.5)
        XCTAssertEqual(next.heightFraction, 0.8)
        XCTAssertEqual(next.vertical, 0.9)
        XCTAssertNotEqual(next.horizontal, 0.4)
        let wide = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 808, containerHeight: 300,
            horizontal: saved.horizontal, vertical: saved.vertical,
            widthFraction: saved.widthFraction, heightFraction: saved.heightFraction))
        XCTAssertEqual(saved.committing(from: narrow, to: wide), saved)
        let resized = wide.resized(dx: 20, dy: 0)
        let afterResize = saved.committing(from: wide, to: resized)
        XCTAssertEqual(afterResize.widthFraction, resized.widthFraction)
        XCTAssertEqual(afterResize.horizontal, resized.horizontal)
        XCTAssertEqual(afterResize.heightFraction, saved.heightFraction)
        XCTAssertEqual(afterResize.vertical, saved.vertical)
    }

}

extension FloatingInspectorLayoutTests {
    func testMagneticDividerAndWindowPresentation() throws {
        let start = try XCTUnwrap(FloatingInspectorLayout(containerWidth: 800, containerHeight: 320,
                       horizontal: 0.5, vertical: 0.4, widthFraction: 0.4, heightFraction: 0.7))
        let right = start.moved(dx: 390 - start.x, dy: 0)
        XCTAssertTrue(right.meetsInspectorDivider(390, inspectorOnRight: true))
        XCTAssertFalse(right.meetsInspectorDivider(430, inspectorOnRight: true))
        let left = start.moved(dx: 410 - start.x - start.width, dy: 0)
        XCTAssertTrue(left.meetsInspectorDivider(410, inspectorOnRight: false))
        XCTAssertFalse(left.meetsInspectorDivider(410, inspectorOnRight: true))
        XCTAssertFalse(start.meetsInspectorDivider(.nan, inspectorOnRight: true))
        // The very same drop geometry must behave differently when magnet
        // is disabled. A vertical-only move or minimized window cannot dock.
        XCTAssertTrue(right.shouldDock(magnet: true, mode: .normal, horizontalDrag: 40,
                                       divider: 390, inspectorOnRight: true))
        XCTAssertFalse(right.shouldDock(magnet: false, mode: .normal, horizontalDrag: 40,
                                        divider: 390, inspectorOnRight: true))
        XCTAssertFalse(right.shouldDock(magnet: true, mode: .normal, horizontalDrag: 0,
                                        divider: 390, inspectorOnRight: true))
        XCTAssertFalse(right.shouldDock(magnet: true, mode: .minimized, horizontalDrag: 40,
                                        divider: 390, inspectorOnRight: true))
        XCTAssertTrue(left.shouldDock(magnet: true, mode: .normal, horizontalDrag: -40,
                                      divider: 410, inspectorOnRight: false))

        XCTAssertEqual(FloatingWindowMode.normal.toggledMinimize.toggledMinimize, .normal)
        XCTAssertEqual(FloatingWindowMode.normal.toggledMaximize.toggledMaximize, .normal)
        XCTAssertEqual(FloatingWindowMode.maximized.toggledMinimize, .minimized)
        XCTAssertEqual(FloatingWindowMode.minimized.toggledMaximize, .maximized)
    }
}

extension FloatingInspectorLayoutTests {
    func testDividerPreviewAndReleaseAgreeNearOuterMagneticEdges() throws {
        let start = try XCTUnwrap(FloatingInspectorLayout(containerWidth:808,containerHeight:300,
            horizontal:0.5,vertical:0.4,widthFraction:0.46,heightFraction:0.7))
        // These are actual attainable inspector split positions, not arbitrary
        // dividers outside the phone workspace.
        let cases: [(x:Double,divider:Double,right:Bool,shouldDock:Bool)] = [
            (414,410,true,true), (414,445,true,false),
            (16,405,false,true), (16,365,false,false)
        ]
        for c in cases {
            let usable = start.containerWidth - LandscapeWorkspaceLayout.dividerWidth
            let fraction = c.right ? (c.divider - LandscapeWorkspaceLayout.dividerWidth)/usable
                                   : (usable - c.divider)/usable
            let split = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth:808,previewFraction:fraction))
            let divider = c.right ? split.previewWidth + LandscapeWorkspaceLayout.dividerWidth : split.inspectorWidth
            XCTAssertEqual(divider,c.divider,accuracy:1e-8)
            let dx = c.x-start.x
            let resolved = start.resolveMove(dx:dx,dy:0,magnet:true,mode:.normal,
                divider:divider,inspectorOnRight:c.right)
            XCTAssertEqual(resolved.preview,start.moved(dx:dx,dy:0))
            XCTAssertEqual(resolved.docks,c.shouldDock)
            XCTAssertEqual(resolved.resting,c.shouldDock ? resolved.preview : start.moved(dx:dx,dy:0,snap:true))
            check(resolved.preview); check(resolved.resting)
            let free = start.resolveMove(dx:dx,dy:0,magnet:false,mode:.normal,
                divider:divider,inspectorOnRight:c.right)
            XCTAssertFalse(free.docks)
            XCTAssertEqual(free.resting,free.preview)
            XCTAssertEqual(free.preview,resolved.preview)
            let minimized = start.resolveMove(dx:dx,dy:0,magnet:true,mode:.minimized,
                divider:divider,inspectorOnRight:c.right)
            XCTAssertFalse(minimized.docks)
            XCTAssertEqual(minimized.resting,start.moved(dx:dx,dy:0,snap:true))
        }
        let maximized=start.resolveMove(dx:50,dy:0,magnet:true,mode:.maximized,
                                        divider:410,inspectorOnRight:true)
        XCTAssertFalse(maximized.docks)
        XCTAssertEqual(maximized.preview,start)
        XCTAssertEqual(maximized.resting,start)
        let invalid=start.resolveMove(dx:50,dy:.nan,magnet:true,mode:.normal,
                                      divider:start.x,inspectorOnRight:true)
        XCTAssertFalse(invalid.docks)
        XCTAssertEqual(invalid.resting,start)
    }
}
