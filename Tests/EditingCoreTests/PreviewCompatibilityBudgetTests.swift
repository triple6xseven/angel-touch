// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PreviewCompatibilityBudgetTests: XCTestCase {
    func testBoundedRecoveryUsesDurationAndPixelFrames() {
        XCTAssertTrue(PreviewCompatibilityBudget.permits(durationTicks: 3000, width: 320, height: 180))
        XCTAssertTrue(PreviewCompatibilityBudget.permits(durationTicks: 18000, width: 640, height: 480))
        XCTAssertFalse(PreviewCompatibilityBudget.permits(durationTicks: 18001, width: 640, height: 480))
        XCTAssertTrue(PreviewCompatibilityBudget.permits(durationTicks: 2880, width: 1920, height: 1080))
        XCTAssertTrue(PreviewCompatibilityBudget.permits(durationTicks: 2880, width: 1080, height: 1920))
        XCTAssertFalse(PreviewCompatibilityBudget.permits(durationTicks: 2881, width: 1920, height: 1080))
        XCTAssertFalse(PreviewCompatibilityBudget.permits(durationTicks: 3000, width: 1920, height: 1080))
    }

    func testRejectsInvalidAndOversizedInputsBeforeMultiplication() {
        for duration in [Int64.min, -1, 0, Int64.max] {
            XCTAssertFalse(PreviewCompatibilityBudget.permits(durationTicks: duration, width: 320, height: 180))
        }
        for (width, height) in [(0, 180), (-1, 180), (321, 180), (2048, 1024), (1920, 1920), (Int.max, Int.max)] {
            XCTAssertFalse(PreviewCompatibilityBudget.permits(durationTicks: 600, width: width, height: height))
        }
    }
}
