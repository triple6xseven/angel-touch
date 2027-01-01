import Foundation
import XCTest

/// Exercise the production framing sheet on an owned synthetic video, not
/// the render-smoke model directly. Slot selection must follow actual media.
final class MultiZoneGestureTests: XCTestCase {
    private func wait(_ message: String, timeout: TimeInterval = 30,
                      _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate:predicate,object:nil)],timeout:timeout)
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }
    private func rect(_ frame: XCUIElement) -> [Double]? {
        guard let value=frame.value as? String else { return nil }
        let parts=value.split(separator:",").compactMap{Double($0)}
        return parts.count == 4 ? parts : nil
    }
    // SwiftUI Text localizes interpolated dimensions, including grouping
    // separators in en_US (the language and locale used by this test).
    // Compare the exact two dimensions, not the incidental formatting.
    private func canvasMatches(_ value: Any?, width: Int, height: Int) -> Bool {
        guard let value = value as? String else { return false }
        let plain = "\(width) × \(height)"
        let locale = Locale(identifier: "en_US")
        let format = IntegerFormatStyle<Int>.number.locale(locale)
        let grouped = "\(width.formatted(format)) × \(height.formatted(format))"
        return value == plain || value == grouped
    }
    func testNativeMultiZoneSelectionReorderAndApply() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-gesture-ui-test","--angel-framing-demo",
                             "-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let crop=app.descendants(matching:.any)["photo.crop.frame"]
        let mode=app.buttons["MultiView"]
        guard wait("Source framing did not open on the real fixture",timeout:100,{
            mode.exists && mode.isHittable && self.rect(crop)==[0,0,640,360]
        }) else { return }
        mode.tap()
        let addSource=app.buttons["framing.zone.add"]
        guard wait("Pinned Add source unavailable",{addSource.isHittable && addSource.isEnabled}) else { return }
        addSource.tap()
        let third=app.buttons["framing.zone.2"]
        guard wait("Third source was not selected",{third.exists && third.isSelected}) else { return }
        addSource.tap()
        let fourth=app.buttons["framing.zone.3"]
        guard wait("Fourth source was not selected at the limit",{
            fourth.exists && fourth.isSelected && !addSource.isEnabled && self.rect(crop) != nil
        }),let initial=rect(crop) else { return }
        XCTAssertGreaterThanOrEqual(fourth.frame.height,44)
        // The unrotated 640×360 demo is aspect-fitted with an 18pt inset.
        // Drag the actual selected source's top-left corner inward.
        let w=min(crop.frame.width-18,(crop.frame.height-18)*640/360),h=w*360/640
        let x=crop.frame.midX-w/2+w*initial[0]/640
        let y=crop.frame.midY-h/2+h*initial[1]/360
        let corner=app.coordinate(withNormalizedOffset:.zero)
            .withOffset(CGVector(dx:x-app.frame.minX,dy:y-app.frame.minY))
        corner.press(forDuration:0.08,thenDragTo:corner.withOffset(CGVector(dx:18,dy:18)))
        guard wait("Zone 4 crop did not change independently",{
            guard let changed=self.rect(crop) else{return false}
            return changed[0]>initial[0] && changed[1]>initial[1] &&
                abs(changed[0]+changed[2]-initial[0]-initial[2])<=1 &&
                abs(changed[1]+changed[3]-initial[1]-initial[3])<=1
        }),let edited=rect(crop) else { return }
        let left=app.buttons["framing.zone.left"]
        guard wait("Move source left not accessible",{left.isHittable && left.isEnabled}) else{return}
        left.tap()
        guard wait("Edited crop did not follow its new slot",{third.isSelected && self.rect(crop)==edited}) else{return}
        fourth.tap()
        guard wait("Other source crop was overwritten",{fourth.isSelected && self.rect(crop) != edited}) else{return}
        let remove=app.buttons["framing.zone.remove"]
        guard wait("Remove focused window unavailable",{remove.isHittable && remove.isEnabled}) else{return}
        remove.tap()
        guard wait("Remove did not preserve the edited neighboring crop",{
            !fourth.exists && third.isSelected && self.rect(crop)==edited && addSource.isEnabled
        }) else{return}
        addSource.tap()
        guard wait("Fourth source could not be re-added",{fourth.isSelected && !addSource.isEnabled}) else{return}
        third.tap()
        guard wait("Re-add replaced the edited crop",{third.isSelected && self.rect(crop)==edited}) else{return}
        let screenshot=XCTAttachment(screenshot:app.screenshot())
        screenshot.name="Four-zone editing after real crop, reorder, remove and re-add"
        screenshot.lifetime = .keepAlways;add(screenshot)
        let apply=app.buttons["framing.apply"]
        guard wait("Apply unavailable",{apply.isHittable && apply.isEnabled && apply.label.contains("1080 × 1920")}) else{return}
        apply.tap()
        let undo=app.buttons["workspace.undo"]
        let canvas=app.buttons["workspace.canvas.size"]
        guard wait("Framing did not commit to the editor",timeout:100,{
            !apply.exists && undo.exists && undo.isEnabled && self.canvasMatches(canvas.value, width: 1080, height: 1920)
        }) else{return}
        let committed = XCTAttachment(screenshot: app.screenshot())
        committed.name = "MultiZone applied at 1080 × 1920"
        committed.lifetime = .keepAlways; add(committed)
        undo.tap()
        guard wait("Framing did not commit as a single undoable edit",timeout:100,{
            undo.exists && !undo.isEnabled && self.canvasMatches(canvas.value, width: 320, height: 180)
        }) else{return}
    }
}
