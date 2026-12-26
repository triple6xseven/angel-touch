// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TimelineViewportTests: XCTestCase {
    private func viewport(_ duration: Int64 = 6_000, _ width: Double = 320,
                          _ zoom: Double = 1) throws -> TimelineViewport {
        try XCTUnwrap(TimelineViewport(durationTicks: duration, viewportWidth: width, zoom: zoom))
    }

    func testZeroDurationRepresentsEmptyTimelineWithoutDivision() throws {
        let v = try viewport(0, 320, 3)
        XCTAssertEqual(v.durationTicks, 0)
        XCTAssertEqual(v.viewportWidth, 320)
        XCTAssertEqual(v.contentWidth, 960)
        for t in [Int64.min, 0, 1, Int64.max] { XCTAssertEqual(v.x(forTick: t), 0) }
        for x in [-Double.infinity, -1, 0, 320, Double.infinity, .nan] {
            XCTAssertEqual(v.tick(atX: x), 0)
        }
        XCTAssertEqual(v.rulerMarks(visibleStartX: 0, visibleWidth: 320), [0])
        XCTAssertTrue(v.rulerMarks(visibleStartX: 1, visibleWidth: 320).isEmpty)
    }

    func testInvalidDurationViewportAndZoomRejected() {
        for d in [Int64.min, -1] {
            XCTAssertNil(TimelineViewport(durationTicks: d, viewportWidth: 320, zoom: 1))
        }
        for w in [Double.nan, .infinity, -.infinity, -1, 0, 160_001, .greatestFiniteMagnitude] {
            XCTAssertNil(TimelineViewport(durationTicks: 1, viewportWidth: w, zoom: 1))
        }
        for zoom in [Double.nan, .infinity, -.infinity, -1, 0, 0.999] {
            XCTAssertNil(TimelineViewport(durationTicks: 1, viewportWidth: 320, zoom: zoom))
        }
    }

    func testFitZoomAndFiniteContentCapKeepRealGapsAndLengths() throws {
        let fit = try viewport(6_000, 600)
        XCTAssertEqual(fit.contentWidth, 600)
        XCTAssertEqual(fit.x(forTick: 600), 60)
        XCTAssertEqual(fit.x(forTick: 1_800) - fit.x(forTick: 600), 120)
        XCTAssertEqual(fit.x(forTick: 4_800) - fit.x(forTick: 1_800), 300)

        let zoomed = try viewport(6_000, 600, 2.5)
        XCTAssertEqual(zoomed.contentWidth, 1_500)
        XCTAssertEqual(zoomed.x(forTick: 600), 150)
        XCTAssertEqual(zoomed.x(forTick: 1_800) - zoomed.x(forTick: 600), 300)
        XCTAssertEqual(zoomed.x(forTick: 4_800) - zoomed.x(forTick: 1_800), 750)

        let capped = try viewport(6_000, 600, .greatestFiniteMagnitude)
        XCTAssertEqual(capped.contentWidth, TimelineViewport.maximumContentWidth)
        XCTAssertEqual(capped.viewportWidth, 600)
        XCTAssertEqual(capped.x(forTick: 6_000), TimelineViewport.maximumContentWidth)
        XCTAssertEqual(try viewport(6_000, 160_000, 1).contentWidth, 160_000)
    }

    func testEndpointsClampingAndNearestSingleTick() throws {
        let v = try viewport(1_000, 500)
        XCTAssertEqual(v.x(forTick: Int64.min), 0)
        XCTAssertEqual(v.x(forTick: 0), 0)
        XCTAssertEqual(v.x(forTick: 1_000), 500)
        XCTAssertEqual(v.x(forTick: Int64.max), 500)
        XCTAssertEqual(v.tick(atX: 0), 0)
        XCTAssertEqual(v.tick(atX: 0.24), 0)
        XCTAssertEqual(v.tick(atX: 0.25), 1)
        XCTAssertEqual(v.tick(atX: 499.75), 1_000)
        XCTAssertEqual(v.tick(atX: 500), 1_000)
        XCTAssertEqual(v.tick(atX: 10_000), 1_000)
        XCTAssertEqual(v.tick(atX: .infinity), 1_000)
        XCTAssertEqual(v.tick(atX: -.infinity), 0)
        XCTAssertEqual(v.tick(atX: -.greatestFiniteMagnitude), 0)
        XCTAssertEqual(v.tick(atX: .nan), 0)
    }

    func testPracticalTimelineRoundTripsAcrossDurationWidthAndZoom() throws {
        for duration in [Int64(1), 2, 600, 6_001, 1_000_003, 5_184_000] {
            for width in [1.0, 287.25, 1024, 160_000] {
                for zoom in [1.0, 1.5, 6, 1000] {
                    let v = try viewport(duration, width, zoom)
                    for i in Int64(0)...128 {
                        let t = duration * i / 128
                        XCTAssertEqual(v.tick(atX: v.x(forTick: t)), t,
                            "duration=\(duration) width=\(width) zoom=\(zoom) tick=\(t)")
                    }
                }
            }
        }
    }

    func testInt64MaximumTimelineMappingStaysBoundedAndMonotone() throws {
        let duration = Int64.max
        let v = try viewport(duration, 777, 999)
        XCTAssertEqual(v.x(forTick: 0), 0)
        XCTAssertEqual(v.x(forTick: duration), v.contentWidth)
        XCTAssertEqual(v.tick(atX: v.contentWidth), duration)
        XCTAssertEqual(v.tick(atX: .infinity), duration)

        let checked = [Int64(0), 1, 1 << 53, duration / 4, duration / 2,
                       duration - 10_000, duration - 2, duration - 1, duration].sorted()
        let points = checked.map { v.x(forTick: $0) }
        XCTAssertEqual(points, points.sorted())
        let restored = points.map { v.tick(atX: $0) }
        XCTAssertEqual(restored, restored.sorted())
        for (original, recovered) in zip(checked, restored) {
            XCTAssertGreaterThanOrEqual(recovered, 0)
            XCTAssertLessThanOrEqual(recovered, duration)
            // Individual ticks are below display precision here; the inverse
            // still agrees in point space (and does not overflow Int64).
            XCTAssertEqual(v.x(forTick: original), v.x(forTick: recovered), accuracy: 1e-8)
        }
        XCTAssertLessThanOrEqual(v.tick(atX: v.contentWidth.nextDown), duration)

        let tiny = try viewport(duration, .leastNonzeroMagnitude, 1)
        XCTAssertGreaterThan(tiny.contentWidth, 0)
        XCTAssertEqual(tiny.tick(atX: tiny.contentWidth), duration)
        XCTAssertEqual(tiny.tick(atX: 0), 0)
    }

    func testAdaptiveRulerAlignsToTimeAndVisibleRangeRatherThanClipCount() throws {
        let fit = try viewport(6_000, 800)
        XCTAssertEqual(fit.rulerMarks(visibleStartX: 0, visibleWidth: 800),
                       Array(stride(from: Int64(0), through: 6_000, by: 600)))
        let zoom = try viewport(6_000, 800, 4)
        XCTAssertEqual(zoom.rulerMarks(visibleStartX: 0, visibleWidth: 800),
                       Array(stride(from: Int64(0), through: 1_500, by: 300)))
        let scrolled = try viewport(60_000, 320, 10)
        XCTAssertEqual(scrolled.rulerMarks(visibleStartX: 300, visibleWidth: 330), [6_000, 9_000])
    }

    func testRulerPanningMatchesFullAbsoluteGridAndNeverShowsClippedMarks() throws {
        let v = try viewport(60_000, 320, 10)
        let full = v.rulerMarks(visibleStartX: 0, visibleWidth: v.contentWidth)
        for start in stride(from: -100.0, through: 3_300.0, by: 41.0) {
            for width in [1.0, 50.0, 320.0, 999.0, 3_200.0] {
                let left = max(0, start), right = min(v.contentWidth, start + width)
                let expected = full.filter {
                    let x = v.x(forTick: $0)
                    return x >= left && x <= right
                }
                XCTAssertEqual(v.rulerMarks(visibleStartX: start, visibleWidth: width), expected)
            }
        }
    }

    func testRulerBoundsAndVisibilityWithHugeInputs() throws {
        let v = try viewport(Int64.max, 160_000)
        let windows: [(Double, Double)] = [
            (0, 160_000), (0, .greatestFiniteMagnitude),
            (80_000, .greatestFiniteMagnitude),
            (-10_000, 60_000), (160_000, 1),
            (-.greatestFiniteMagnitude, .greatestFiniteMagnitude),
            (.greatestFiniteMagnitude, .greatestFiniteMagnitude),
            (80_001, 10.1), (80_000, 20_000)
        ]
        for (start, width) in windows {
            let marks = v.rulerMarks(visibleStartX: start, visibleWidth: width)
            XCTAssertLessThanOrEqual(marks.count, TimelineViewport.maximumRulerMarks)
            XCTAssertEqual(marks, Array(Set(marks)).sorted())
            for mark in marks {
                XCTAssertGreaterThanOrEqual(mark, 0)
                XCTAssertLessThanOrEqual(mark, v.durationTicks)
                XCTAssertGreaterThanOrEqual(v.x(forTick: mark), max(0, start))
                XCTAssertLessThanOrEqual(v.x(forTick: mark), min(v.contentWidth, start + width))
            }
        }
        for width in [0.0, -1, .nan, .infinity, -.infinity] {
            XCTAssertTrue(v.rulerMarks(visibleStartX: 0, visibleWidth: width).isEmpty)
        }
        for start in [Double.nan, .infinity, -.infinity, 160_001] {
            XCTAssertTrue(v.rulerMarks(visibleStartX: start, visibleWidth: 100).isEmpty)
        }
    }
}
