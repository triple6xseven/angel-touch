import XCTest
import Foundation
@testable import EditingCore

final class AdjustmentRulerScaleTests: XCTestCase {
    func testPrecisionRulerIsSeparateAndOffByDefault() throws {
        let suite = "angel.ruler.preference.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(AdjustmentRulerPreference.defaultEnabled)
        XCTAssertNil(defaults.object(forKey: AdjustmentRulerPreference.storageKey))
        defaults.register(defaults: [AdjustmentRulerPreference.storageKey: AdjustmentRulerPreference.defaultEnabled])
        XCTAssertFalse(defaults.bool(forKey: AdjustmentRulerPreference.storageKey))
        defaults.set(true, forKey: AdjustmentRulerPreference.storageKey)
        XCTAssertTrue(defaults.bool(forKey: AdjustmentRulerPreference.storageKey))
        defaults.set(false, forKey: AdjustmentRulerPreference.storageKey)
        XCTAssertFalse(defaults.bool(forKey: AdjustmentRulerPreference.storageKey))
    }

    func testRangeAndDrag() throws {
        let scale = try XCTUnwrap(AdjustmentRulerScale(range: 0...1, neutral: 1))
        XCTAssertEqual(scale.dragged(from: 0.5, translation: -50, travel: 100), 1)
        XCTAssertEqual(scale.dragged(from: 0.5, translation: 50, travel: 100), 0)
        XCTAssertEqual(scale.dragged(from: 0.5, translation: -25, travel: 100), 0.75)
        XCTAssertEqual(scale.dragged(from: 0.5, translation: -50, travel: 200), 0.75)
        XCTAssertEqual(scale.dragged(from: 0.5, translation: 0, travel: 100), 0.5)
        XCTAssertEqual(scale.dragged(from: 0.995, translation: 0, travel: 100), 0.995)
        XCTAssertEqual(scale.dragged(from: 0.5, translation: .nan, travel: 100), 0.5)
    }
    func testSlowHorizontalPanStillBeginsWithZeroVelocity() {
        let admit = AdjustmentRulerScale.acceptsHorizontalPan
        XCTAssertTrue(admit(12, 1, 0, 0))
        XCTAssertTrue(admit(-8, 1, 0, 20))
        XCTAssertFalse(admit(1, 12, 30, 0))
        XCTAssertFalse(admit(7, 7, 30, 0))
        XCTAssertTrue(admit(0, 0, -30, 2))
        XCTAssertFalse(admit(0, 0, 2, 30))
        XCTAssertFalse(admit(0, 0, 0, 0))
        XCTAssertFalse(admit(.nan, 0, 30, 0))
    }
    func testNeutralStepAndAccessibleIncrement() throws {
        let scale = try XCTUnwrap(AdjustmentRulerScale(range: -50...50, step: 1, neutral: 0))
        XCTAssertEqual(scale.value(0.2), 0)
        XCTAssertEqual(scale.value(0.8), 1)
        XCTAssertEqual(scale.increment(0, direction: -1), -1)
        XCTAssertEqual(scale.increment(50, direction: 1), 50)
        XCTAssertEqual(scale.detent(-50), 0)
        XCTAssertEqual(scale.detent(0), 5)
        XCTAssertEqual(scale.detent(50), 10)
        XCTAssertNil(AdjustmentRulerScale(range: 1...1))
        XCTAssertNil(AdjustmentRulerScale(range: 0...1, step: 0))
        XCTAssertNil(AdjustmentRulerScale(range: 0...1, neutral: 2))
    }
}
