import XCTest

/// A mounted-control witness: the saved recipe readout, not the ruler's
/// drawing or an internal callback, must move and undo after a real drag.
final class PhotoAdjustmentGestureTests: XCTestCase {
    private func wait(_ message: String, timeout: TimeInterval = 30,
                      _ predicate: @escaping () -> Bool) -> Bool {
        let condition = NSPredicate { _, _ in predicate() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: nil)], timeout: timeout)
        XCTAssertEqual(result, .completed, message)
        return result == .completed
    }
    private func value(_ element: XCUIElement) -> Double? {
        (element.value as? String).flatMap(Double.init)
    }
    func testNativeAdjustmentDragAcrossThemes() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        for glass in [false, true] {
            for precision in [false, true] {
                let app = XCUIApplication()
                app.launchArguments = ["--angel-slider-ui-test",
                    glass ? "--angel-glass-demo" : "--angel-slider-classic",
                    precision ? "--angel-precision-rulers" : "--angel-slider-legacy",
                    "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
                app.launch()
                let readout = app.buttons["photo.adjustment.value.Exposure"]
                let control = app.descendants(matching: .any)[precision ? "adjustment.ruler.Exposure" : "photo.adjustment.Exposure"]
                let undo = app.buttons["photo.undo"], redo = app.buttons["photo.redo"]
                let expectedTheme = glass ? "angelGlass" : "classic"
                guard wait("Adjustment fixture/control not mounted in \(expectedTheme), precision=\(precision)", timeout: 100, {
                    control.exists && control.isHittable && control.isEnabled && readout.isEnabled && self.value(readout) == 0 &&
                    undo.exists && undo.value as? String == expectedTheme
                }) else {
                    let hierarchy = XCTAttachment(string: app.debugDescription)
                    hierarchy.name = "Adjustment accessibility hierarchy"
                    hierarchy.lifetime = .keepAlways; add(hierarchy)
                    return
                }
                let start = control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let move = control.frame.width * (precision ? -0.28 : 0.28)
                start.press(forDuration: 0.08, thenDragTo: start.withOffset(CGVector(dx: move, dy: 0)))
                guard wait("Actual drag did not change exposure", { (self.value(readout) ?? 0) > 0.20 }),
                      let changed = value(readout) else { return }
                guard wait("Undo unavailable after drag", { undo.exists && undo.isHittable && undo.isEnabled }) else { return }
                undo.tap()
                guard wait("One Undo did not restore original exposure", { self.value(readout) == 0 }) else { return }
                redo.tap()
                guard wait("Redo did not restore exact exposure", { self.value(readout) == changed }) else { return }
                let evidence = XCTAttachment(screenshot: app.screenshot())
                evidence.name = "Adjustment · glass=\(glass) precision=\(precision)"
                evidence.lifetime = .keepAlways; add(evidence)
                app.terminate()
            }
        }
    }
}
