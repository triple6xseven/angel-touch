// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class TimelineWorkbenchTests: XCTestCase {
    typealias Desk = TimelineWorkbench

    func testEverySetRetainsAllCommonToolsOnce() {
        var settings = Desk()
        let baseline = Set(settings.tools)
        var modes = Set<String>()
        for mode in Desk.Mode.allCases {
            XCTAssertEqual(settings.mode, mode)
            XCTAssertTrue(modes.insert(mode.rawValue).inserted)
            let items = settings.tools
            XCTAssertEqual(items.count, Set(items).count)
            XCTAssertTrue(baseline.isSubset(of: Set(items)))
            XCTAssertTrue(items.contains(.selection))
            XCTAssertTrue(items.contains(.waveform))
            XCTAssertTrue(items.contains(.command(.zoomIn)))
            XCTAssertTrue(items.contains(.command(.clipList)))
            XCTAssertFalse(items.contains(.command(.help)))
            settings.cycle()
        }
        XCTAssertEqual(settings.mode, .edit)
    }

    func testSwitchingToSoundOrReviewMakesTheActionImmediatelyReachable() {
        var settings = Desk()
        settings.mode = .marks
        XCTAssertEqual(settings.tools.first, .selection)
        settings.mode = .audio
        XCTAssertEqual(settings.tools.first, .command(.soundLibrary))
        settings.mode = .review
        XCTAssertEqual(settings.tools.first, .command(.review))
    }

    func testPersonalOrderAndReversibleBounds() throws {
        var settings = Desk()
        XCTAssertFalse(settings.togglePin(.help))
        XCTAssertFalse(settings.togglePin(.layout))
        XCTAssertEqual(settings.mode, .edit)
        XCTAssertTrue(settings.togglePin(.fit))
        XCTAssertTrue(settings.togglePin(.stepForward))
        XCTAssertEqual(settings.pins.count, Desk.maxPins)
        XCTAssertFalse(settings.togglePin(.stepBack))
        XCTAssertFalse(settings.move(.stepForward, earlier: false))
        XCTAssertFalse(settings.move(.stepBack, earlier: true))
        for _ in 1..<Desk.maxPins { XCTAssertTrue(settings.move(.stepForward, earlier: true)) }
        XCTAssertFalse(settings.move(.stepForward, earlier: true))
        XCTAssertEqual(settings.tools.first, .command(.stepForward))
        XCTAssertEqual(settings.tools.count, Set(settings.tools).count)
        XCTAssertEqual(Array(settings.tools.prefix(Desk.maxPins)), settings.pins.map(Desk.Item.command))
        for pin in settings.pins.dropFirst() { XCTAssertTrue(settings.togglePin(pin)) }
        XCTAssertFalse(settings.togglePin(.stepForward))
        XCTAssertEqual(settings.pins, [.stepForward])
        settings.resetPins()
        XCTAssertEqual(settings.pins, Desk.defaults)
        XCTAssertEqual(settings.mode, .custom)
    }

    func testWindowRestorationIncludesNoProjectData() {
        var left = Desk()
        left.showOverview = false
        left.preferNavigator = true
        left.shortLanes = true
        left.togglePin(.toggleMulti)
        var right = Desk(restoring: left.saved)
        XCTAssertEqual(right, left)
        right.cycle()
        right.togglePin(.timecode)
        right.shortLanes = false
        XCTAssertNotEqual(right, left)
        XCTAssertTrue(left.pins.contains(.timecode))
        XCTAssertTrue(left.shortLanes)
        XCTAssertEqual(Desk(restoring: right.saved), right)
    }

    func testStaleOrPartialSceneValuesCannotDropUnrelatedControls() {
        for malformed in ["", "2|marks|1|0|1|fit", "1|missing|1|0|1|fit", "1|custom|y|1|0|fit",
                          "1|edit|0|0|0|", "1|review|0|1|0|addMarker,,fit", "1|custom|0|1|0|fit,fit",
                          "1|marks|0|0|1|layout", "1|audio|0|0|0|fit,missing", "1|review|0|0|0|jog|",
                          "1|custom|1|1|1|jog,fit,addMarker,markIn,markOut,find,review,timecode,clipList",
                          String(repeating: "m", count: 800)] {
            XCTAssertEqual(Desk(restoring: malformed), Desk())
        }
    }

    func testSizePolicyForPhoneFloatingWindowsAndLargeText() {
        var settings = Desk()
        settings.preferNavigator = true
        let examples: [Double] = [206, 274, 299, 320, 375, 414, 427, 614, 739, 740, 812, 919, 920, 1024, 1366, 1920]
        for width in examples {
            for large in [false, true] {
                let layout = Desk.Layout(width: width, settings: settings, largeText: large, focus: false)
                XCTAssertEqual(layout.docked, width >= (large ? 920 : 740))
                if layout.docked {
                    XCTAssertGreaterThanOrEqual(layout.navigator, 264)
                    XCTAssertGreaterThanOrEqual(width - 8 - layout.navigator, 468)
                }
                XCTAssertGreaterThanOrEqual(width - layout.navigator - layout.overview - 100, 92)
                if width < 370 { XCTAssertEqual(layout.overview, 0) }
                if large { XCTAssertFalse(layout.expandedSwitcher) }
                let hidden = Desk.Layout(width: width, settings: settings, largeText: large, focus: true)
                XCTAssertFalse(hidden.docked)
                XCTAssertEqual(hidden.overview, 0)
                XCTAssertFalse(hidden.showsProfileName)
            }
        }
        XCTAssertTrue(settings.preferNavigator)
        for width: Double in [.infinity, .nan, -.infinity, -1, 0] {
            let layout = Desk.Layout(width: width, settings: settings, largeText: false, focus: false)
            XCTAssertFalse(layout.docked)
            XCTAssertEqual(layout.overview, 0)
        }
    }

    func testBindingsShareTheEditableKeyboardMap() throws {
        var keys = TimelineKeyboard()
        for (command, key) in [(TimelineCommand.layout, "u"), (.cycleTools, "t"),
                               (.focusWorkspace, "h"), (.toggleNavigator, "b")] {
            let shortcut = try TimelineShortcut(key, .shift)
            XCTAssertEqual(keys.command(for: shortcut), command)
            try keys.set(nil, for: command)
            XCTAssertNil(keys.command(for: shortcut))
            XCTAssertNil(try TimelineKeyboard(saved: keys.encoded())[command])
        }
    }
}
