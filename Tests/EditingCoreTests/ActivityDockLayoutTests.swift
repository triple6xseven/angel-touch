// SPDX-License-Identifier: MIT
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import XCTest
@testable import EditingCore

final class ActivityDockLayoutTests: XCTestCase {
    typealias Dock = ActivityDockLayout
    private let desktop = CGSize(width: 1_300, height: 900)

    func testEveryAnchorUsesTheSafeContainer() {
        for anchor in Dock.Anchor.allCases {
            let dock = Dock(container: desktop, anchor: anchor, mode: .tab, accessibility: true)
            XCTAssertEqual(dock.anchor, anchor)
            XCTAssertEqual(dock.mode, .tab)
            XCTAssertEqual(dock.frame.size, CGSize(width: 46, height: 46))
            switch anchor {
            case .topLeft, .middleLeft, .bottomLeft: XCTAssertEqual(dock.frame.minX, 8)
            case .topRight, .middleRight, .bottomRight: XCTAssertEqual(dock.frame.maxX, desktop.width - 8)
            }
            switch anchor {
            case .topLeft, .topRight: XCTAssertEqual(dock.frame.minY, 8)
            case .middleLeft, .middleRight: XCTAssertEqual(dock.frame.midY, desktop.height / 2)
            case .bottomLeft, .bottomRight: XCTAssertEqual(dock.frame.maxY, desktop.height - 8)
            }
        }
    }

    func testMiniRestoresTextAfterTemporarySplitViewOrAccessibilityClamp() {
        func mini(_ width: CGFloat, accessibility: Bool = false) -> Dock {
            Dock(container: CGSize(width: width, height: 300), anchor: .middleRight,
                 mode: .mini, accessibility: accessibility)
        }
        let wide = mini(1_300)
        XCTAssertEqual(wide.frame.size, CGSize(width: 274, height: 50))
        XCTAssertEqual(mini(236).frame.width, 220)
        XCTAssertEqual(mini(235).frame.size, CGSize(width: 50, height: 50))
        XCTAssertEqual(mini(1_300, accessibility: true).frame.size, CGSize(width: 50, height: 50))
        XCTAssertEqual(mini(206).snapped(after: .zero), .middleRight)
        XCTAssertEqual(mini(1_300), wide)
    }

    func testPanelExpandsForLargeTypeAndGivesUpMarginsBeforeButtonSpace() {
        func size(_ container: CGSize, accessibility: Bool) -> CGSize {
            Dock(container: container, anchor: .bottomRight, mode: .panel, accessibility: accessibility).frame.size
        }
        XCTAssertEqual(size(desktop, accessibility: false), CGSize(width: 370, height: 420))
        XCTAssertEqual(size(desktop, accessibility: true), CGSize(width: 370, height: 520))
        XCTAssertEqual(size(CGSize(width: 320, height: 280), accessibility: true), CGSize(width: 304, height: 264))
        XCTAssertEqual(size(CGSize(width: 228, height: 92), accessibility: false), CGSize(width: 220, height: 88))
        XCTAssertEqual(size(CGSize(width: 178, height: 60), accessibility: true), CGSize(width: 178, height: 60))
    }

    func testSnapUsesTranslatedCenterAndNearestOfThreeRows() {
        let dock = Dock(container: desktop, anchor: .topLeft, mode: .panel, accessibility: false)
        // The panel has 914 horizontal and 464 vertical points of travel.
        XCTAssertEqual(dock.snapped(after: CGSize(width: 456, height: 115)), .topLeft)
        XCTAssertEqual(dock.snapped(after: CGSize(width: 458, height: 117)), .middleRight)
        XCTAssertEqual(dock.snapped(after: CGSize(width: 100, height: 347)), .middleLeft)
        XCTAssertEqual(dock.snapped(after: CGSize(width: 958, height: 349)), .bottomRight)
        let middle = Dock(container: desktop, anchor: .middleRight, mode: .panel, accessibility: false)
        XCTAssertEqual(middle.snapped(after: CGSize(width: -458, height: -117)), .topLeft)
        XCTAssertEqual(middle.dragged(by: CGSize(width: -44, height: 29)),
                       middle.frame.offsetBy(dx: -44, dy: 29))
        let huge = CGSize(width: 50_000, height: 50_000)
        let bottom = Dock(container: desktop, anchor: .bottomRight, mode: .panel, accessibility: false)
        XCTAssertEqual(dock.dragged(by: huge), bottom.frame)
        XCTAssertEqual(bottom.dragged(by: CGSize(width: -huge.width, height: -huge.height)), dock.frame)
    }

    func testFullWidthAndHeightPanelCanChangeItsRestoredAnchorWithoutLeavingSafeArea() {
        let phone = CGSize(width: 320, height: 390)
        let full = Dock(container: phone, anchor: .topRight, mode: .panel, accessibility: true)
        let drag = CGSize(width: -100, height: 120)
        XCTAssertEqual(full.dragged(by: drag), full.frame)
        XCTAssertEqual(full.snapped(after: CGSize(width: -3, height: 5)), .topRight)
        XCTAssertEqual(full.snapped(after: CGSize(width: 0, height: 55)), .middleRight)
        let moved = full.snapped(after: drag)
        XCTAssertEqual(moved, .bottomLeft)
        let mini = Dock(container: phone, anchor: moved, mode: .mini, accessibility: false)
        XCTAssertEqual(mini.frame.minX, 8)
        XCTAssertEqual(mini.frame.maxY, phone.height - 8)
    }

    func testNoOffscreenFramesOrAccidentalAnchorChangesDuringResize() {
        for width in [CGFloat(0), 22, 44, 46, 50, 206, 274, 299, 320, 427, 614, 960, 1_300] {
            for height in [CGFloat(0), 19, 44, 52, 88, 123.5, 375, 640, 1_024] {
                for anchor in Dock.Anchor.allCases {
                    for mode in [Dock.Mode.tab, .mini, .panel] {
                        let dock = Dock(container: CGSize(width: width, height: height),
                                        anchor: anchor, mode: mode, accessibility: false)
                        XCTAssertEqual(dock.snapped(after: .zero), anchor)
                        XCTAssertEqual(dock.dragged(by: .zero), dock.frame)
                        XCTAssertGreaterThanOrEqual(dock.frame.width, min(44, width))
                        XCTAssertGreaterThanOrEqual(dock.frame.height, min(44, height))
                        for delta in [CGSize.zero, CGSize(width: -910, height: 873), CGSize(width: 999, height: -200)] {
                            let frame = dock.dragged(by: delta)
                            XCTAssertEqual(frame.size, dock.frame.size)
                            XCTAssertGreaterThanOrEqual(frame.minX, 0)
                            XCTAssertGreaterThanOrEqual(frame.minY, 0)
                            XCTAssertLessThanOrEqual(frame.maxX, width)
                            XCTAssertLessThanOrEqual(frame.maxY, height)
                        }
                    }
                }
            }
        }
    }

    func testInvalidMeasurementsAndGesturesStayFinite() {
        let empty = Dock(container: CGSize(width: CGFloat.nan, height: -4),
                         anchor: .middleLeft, mode: .mini, accessibility: false)
        XCTAssertEqual(empty.frame, .zero)
        let invalid = CGSize(width: CGFloat.infinity, height: CGFloat.nan)
        let dock = Dock(container: desktop, anchor: .bottomRight, mode: .panel, accessibility: true)
        XCTAssertEqual(dock.dragged(by: invalid), dock.frame)
        XCTAssertEqual(dock.snapped(after: invalid), dock.anchor)
    }
}
