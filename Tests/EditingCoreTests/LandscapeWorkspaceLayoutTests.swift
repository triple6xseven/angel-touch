import XCTest
@testable import EditingCore

final class LandscapeWorkspaceLayoutTests: XCTestCase {
    func testWidthAndClamping() throws {
        for width in [500.0, 568, 640, 760, 808, 896, 1024, 1366] {
            for fraction in [-1.0, 0, 0.2, 0.5, 0.8, 1, 2, .nan, .infinity] {
                let layout = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: width, previewFraction: fraction))
                XCTAssertGreaterThanOrEqual(layout.previewWidth, LandscapeWorkspaceLayout.minimumPanelWidth)
                XCTAssertGreaterThanOrEqual(layout.inspectorWidth, LandscapeWorkspaceLayout.minimumPanelWidth)
                XCTAssertEqual(layout.previewWidth + layout.inspectorWidth + LandscapeWorkspaceLayout.dividerWidth, width, accuracy: 1e-8)
                for delta in [-10000.0, -40, 0, 40, 10000, .nan, .infinity] {
                    let resized = layout.resized(translation: delta)
                    XCTAssertGreaterThanOrEqual(resized.previewWidth, LandscapeWorkspaceLayout.minimumPanelWidth)
                    XCTAssertGreaterThanOrEqual(resized.inspectorWidth, LandscapeWorkspaceLayout.minimumPanelWidth)
                    XCTAssertEqual(resized.previewWidth + resized.inspectorWidth, layout.usableWidth, accuracy: 1e-8)
                }
            }
        }
        XCTAssertNil(LandscapeWorkspaceLayout(containerWidth: 499, previewFraction: 0.5))
        XCTAssertNil(LandscapeWorkspaceLayout(containerWidth: .nan, previewFraction: 0.5))
    }

    func testResizeAndRestore() throws {
        let start = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 808, previewFraction: 0.5))
        let moved = start.resized(translation: 50)
        XCTAssertEqual(moved.previewWidth, start.previewWidth + 50, accuracy: 1e-8)
        XCTAssertEqual(moved.inspectorWidth, start.inspectorWidth - 50, accuracy: 1e-8)
        let restored = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 808, previewFraction: moved.previewFraction))
        XCTAssertEqual(restored.previewWidth, moved.previewWidth, accuracy: 1e-8)
        let narrow = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 500, previewFraction: moved.previewFraction))
        XCTAssertEqual(narrow.previewWidth, 228)
        XCTAssertEqual(narrow.inspectorWidth, 228)
    }

    func testSignedEndpointsAndTemporaryNarrowClamp() throws {
        let wide = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 780, previewFraction: 0.66))
        XCTAssertEqual(wide.resized(translation: -10000).previewWidth, 228)
        XCTAssertEqual(wide.resized(translation: 10000).inspectorWidth, 228)
        XCTAssertEqual(wide.resized(translation: 0), wide)
        XCTAssertEqual(wide.resized(translation: -50).previewWidth, wide.previewWidth - 50, accuracy: 1e-8)
        let narrow = try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 560, previewFraction: 0.66))
        XCTAssertEqual(narrow.previewWidth, 288)
        XCTAssertEqual(narrow.resized(translation: 24).previewWidth, narrow.previewWidth)
        XCTAssertEqual(try XCTUnwrap(LandscapeWorkspaceLayout(containerWidth: 780, previewFraction: 0.66)), wide)
    }
}

extension LandscapeWorkspaceLayoutTests {
    func testTrailingCommandRailOnlyWhenAllTargetsAndEditingSpaceFit() {
        XCTAssertTrue(LandscapeWorkspaceLayout.usesTrailingCommands(width: 340, height: 284))
        XCTAssertTrue(LandscapeWorkspaceLayout.usesTrailingCommands(width: 520, height: 320))
        XCTAssertFalse(LandscapeWorkspaceLayout.usesTrailingCommands(width: 339, height: 320))
        XCTAssertFalse(LandscapeWorkspaceLayout.usesTrailingCommands(width: 520, height: 283))
        XCTAssertFalse(LandscapeWorkspaceLayout.usesTrailingCommands(width: .nan, height: 320))
        XCTAssertFalse(LandscapeWorkspaceLayout.usesTrailingCommands(width: 520, height: .infinity))
    }
}
