// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundEditWindowTests: XCTestCase {
    typealias Point = SoundEditWindow.Point

    private func view(_ frames: Int64) throws -> SoundEditWindow {
        let plan = try SoundConversionPlan(sampleRate: 192_000, channels: 1, frames: frames,
                                           sourceBytes: 1200, supported: [.wavFloat32, .aac96])
        return SoundEditWindow(input: plan)
    }

    func testBoundariesStayReachableAt64X() throws {
        for length: Int64 in [1, 21, 64, 65, 960_001, 3_900_000_000] {
            var window = try view(length)
            XCTAssertNil(window.frame(at: .nan))
            XCTAssertNil(window.frame(at: .infinity))
            window.setZoom(.max, around: .max)
            XCTAssertEqual(window.zoom, min(64, Int(length)))
            XCTAssertEqual(window.frame(at: 1), length)
            XCTAssertEqual(window.fraction(.max), 1)
            window.pan(to: .min)
            XCTAssertEqual(window.frame(at: -1), 0)
            for x in 0...60 {
                window.pan(to: Int64(x) * length / 60)
                for q in 0...20 {
                    let frame = try XCTUnwrap(window.frame(at: Double(q) / 20))
                    XCTAssertEqual(window.frame(at: window.fraction(frame)), frame)
                }
            }
            window.setZoom(0, around: .min)
            XCTAssertEqual(window.visible, 0..<length)
            XCTAssertEqual(window.maxOffset, 0)
        }
    }

    func testExplicitNumericValuesNeverCrossOrShortenWithoutConsent() throws {
        var settings = SoundEditSettings(frames: 20)
        settings.selection = 5..<10
        XCTAssertEqual(Point.start.limits(settings, frames: 20), 0...9)
        XCTAssertEqual(Point.end.limits(settings, frames: 20), 6...20)
        XCTAssertNil(Point.start.setting(10, in: settings, frames: 20))
        XCTAssertNil(Point.end.setting(21, in: settings, frames: 20))
        XCTAssertEqual(Point.end.setting(6, in: settings, frames: 20)?.selection, 5..<6)
        settings.fadeOut = 2
        XCTAssertEqual(Point.fadeIn.limits(settings, frames: 20), 0...3)
        settings.mode = .cut
        XCTAssertEqual(Point.fadeIn.limits(settings, frames: 20), 0...13)
        settings.mode = .mute
        XCTAssertEqual(Point.fadeIn.limits(settings, frames: 20), 0...18)
        XCTAssertNil(Point.fadeIn.setting(19, in: settings, frames: 20))
    }

    func testCoincidentHandlesChooseRequestedEdge() throws {
        let win = try view(101)
        XCTAssertEqual(win.closest(to: 11, in: 10..<12, preferred: .start), .start)
        XCTAssertEqual(win.closest(to: 11, in: 10..<12, preferred: .end), .end)
        XCTAssertEqual(win.closest(to: .min, in: 10..<12, preferred: .end), .start)
        XCTAssertEqual(win.closest(to: .max, in: 10..<12, preferred: .start), .end)
    }
}
