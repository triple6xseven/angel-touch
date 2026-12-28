import Foundation
import XCTest
@testable import EditingCore

final class ClipTimeMapTests: XCTestCase {
    func testEveryUnitSpeedBoundaryAndSampleInBothDirections() throws {
        for reverse in [false, true] {
            let map = try XCTUnwrap(ClipTimeMap(sourceStart: 41, sourceDuration: 97,
                timelineStart: 500, timelineDuration: 97, reversed: reverse))
            XCTAssertTrue(map.isUnitSpeed)
            for local in Int64(0)...97 {
                let boundary = reverse ? 138 - local : 41 + local
                XCTAssertEqual(map.sourceBoundary(atTimelineTick: 500 + local), boundary)
                XCTAssertEqual(map.timelineBoundary(atSourceTick: boundary), 500 + local)
                XCTAssertEqual(map.sourceSample(atTimelineTick: 500 + local),
                    local == 97 ? nil : (reverse ? boundary - 1 : boundary))
            }
            XCTAssertNil(map.sourceBoundary(atTimelineTick: 499))
            XCTAssertNil(map.sourceBoundary(atTimelineTick: 598))
            XCTAssertNil(map.timelineBoundary(atSourceTick: 40))
        }
    }

    func testPiecewiseCurveAndAdjacentHalfOpenRanges() throws {
        // First 600 source ticks take 1200 timeline ticks; next 1200 take 600.
        let knots: [ClipTimeMap.Knot] = [
            .init(timelineOffset: 0, sourceOffset: 0),
            .init(timelineOffset: 1200, sourceOffset: 600),
            .init(timelineOffset: 1800, sourceOffset: 1800)]
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 100, sourceDuration: 1800,
            timelineStart: 50, timelineDuration: 1800, knots: knots))
        XCTAssertFalse(map.isUnitSpeed)
        XCTAssertEqual(map.sourceSample(atTimelineTick: 650), 400)
        XCTAssertEqual(map.sourceBoundary(atTimelineTick: 1250), 700)
        XCTAssertEqual(map.sourceSample(atTimelineTick: 1550), 1300)
        XCTAssertEqual(map.timelineBoundary(atSourceTick: 1300), 1550)
        XCTAssertEqual(map.timelineRange(forSourceRange: 100..<700), 50..<1250)
        XCTAssertEqual(map.timelineRange(forSourceRange: 700..<1900), 1250..<1850)
        XCTAssertEqual(map.timelineRange(forSourceRange: 0..<101), 50..<52)
        XCTAssertNil(map.timelineRange(forSourceRange: 1900..<2000))
        XCTAssertNil(map.sourceSample(atTimelineTick: 1850))
        XCTAssertEqual(map.sourcePosition(elapsedTimelineTicks: 1200.5), 701)
        XCTAssertEqual(map.sourcePosition(elapsedTimelineTicks: 600.5), 400.25)
        XCTAssertNil(map.sourcePosition(elapsedTimelineTicks: .nan))
        XCTAssertNil(map.sourcePosition(elapsedTimelineTicks: -0.5))
    }

    func testFullWidthArithmeticAndLargeOrigins() throws {
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 0, sourceDuration: Int64.max,
            timelineStart: 0, timelineDuration: Int64.max - 1))
        XCTAssertEqual(map.sourceBoundary(atTimelineTick: Int64.max - 1), Int64.max)
        XCTAssertEqual(map.sourceBoundary(atTimelineTick: Int64.max - 2), Int64.max - 2)
        XCTAssertEqual(map.timelineBoundary(atSourceTick: Int64.max - 1), Int64.max - 2)
        let late = try XCTUnwrap(ClipTimeMap(sourceStart: Int64.max - 100, sourceDuration: 100,
             timelineStart: Int64.max - 200, timelineDuration: 200))
        XCTAssertEqual(late.sourceSample(atTimelineTick: Int64.max - 1), Int64.max - 1)
        XCTAssertEqual(late.timelineBoundary(atSourceTick: Int64.max), Int64.max)
    }

    func testExhaustiveSmallRateMapsMatchIndependentIntegerOracle() throws {
        for source in Int64(1)...32 {
            for timeline in Int64(1)...32 {
                for reverse in [false, true] {
                    let map = try XCTUnwrap(ClipTimeMap(sourceStart: 10, sourceDuration: source,
                        timelineStart: 20, timelineDuration: timeline, reversed: reverse))
                    for i in Int64(0)...timeline {
                        let offset = i * source / timeline
                        XCTAssertEqual(map.sourceBoundary(atTimelineTick: 20 + i),
                                       reverse ? 10 + source - offset : 10 + offset)
                    }
                    for i in Int64(0)...source {
                        let offset = reverse ? source - i : i
                        XCTAssertEqual(map.timelineBoundary(atSourceTick: 10 + i),
                                       20 + offset * timeline / source)
                    }
                }
            }
        }
    }

    func testCollapsedRangesRejectedAndReverseCurve() throws {
        let fast = try XCTUnwrap(ClipTimeMap(sourceStart: 10, sourceDuration: 8,
            timelineStart: 20, timelineDuration: 2))
        XCTAssertNil(fast.timelineRange(forSourceRange: 10..<11))
        let slow = try XCTUnwrap(ClipTimeMap(sourceStart: 10, sourceDuration: 2,
            timelineStart: 20, timelineDuration: 8))
        XCTAssertNil(slow.sourceRange(forTimelineRange: 20..<21))
        let rev = try XCTUnwrap(ClipTimeMap(sourceStart: 10, sourceDuration: 8,
            timelineStart: 20, timelineDuration: 4, reversed: true,
            knots: [.init(timelineOffset: 0, sourceOffset: 0),
                    .init(timelineOffset: 1, sourceOffset: 4),
                    .init(timelineOffset: 4, sourceOffset: 8)]))
        XCTAssertEqual(rev.sourceSample(atTimelineTick: 20), 17)
        XCTAssertEqual(rev.sourceBoundary(atTimelineTick: 21), 14)
        XCTAssertEqual(rev.timelineRange(forSourceRange: 14..<18), 20..<21)
        XCTAssertEqual(rev.sourceRange(forTimelineRange: 21..<24), 10..<14)
    }

    func testInvalidCurvesAndOverflowFailBeforeUse() {
        func knot(_ t: Int64, _ s: Int64) -> ClipTimeMap.Knot { .init(timelineOffset: t, sourceOffset: s) }
        let invalid: [[ClipTimeMap.Knot]] = [
            [], [knot(0, 0)], [knot(0, 0), knot(4, 3)],
            [knot(0, 0), knot(0, 1), knot(4, 4)],
            [knot(0, 0), knot(2, 0), knot(4, 4)],
            [knot(0, 0), knot(3, 5), knot(4, 4)]]
        for points in invalid {
            XCTAssertNil(ClipTimeMap(sourceStart: 0, sourceDuration: 4,
                timelineStart: 0, timelineDuration: 4, knots: points))
        }
        XCTAssertNil(ClipTimeMap(sourceStart: Int64.max, sourceDuration: 1, timelineStart: 0, timelineDuration: 1))
        XCTAssertNil(ClipTimeMap(sourceStart: 0, sourceDuration: 1, timelineStart: Int64.max, timelineDuration: 1))
        XCTAssertNil(ClipTimeMap(sourceStart: 0, sourceDuration: 0, timelineStart: 0, timelineDuration: 1))
        XCTAssertNil(ClipTimeMap(sourceStart: -1, sourceDuration: 1, timelineStart: 0, timelineDuration: 1))
    }

    func testOldDocumentSchemaAndEditSemanticsUnchanged() throws {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 1000)
        for reverse in [false, true] {
            let clip = Clip(assetID: asset.id, sourceStartTicks: 150,
                            sourceDurationTicks: 600, timelineStartTicks: 20, reversed: reverse)
            let original = Project(assets: [asset], clips: [clip])
            let bytes = try JSONEncoder().encode(original)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["version"] as? Int, Project.formatVersion)
            XCTAssertEqual(try JSONDecoder().decode(Project.self, from: bytes), original)
            var trimmed = original
            try trimmed.trim(clipID: clip.id, sourceStartTicks: 200, sourceDurationTicks: 300)
            let result = try XCTUnwrap(trimmed.clips.first)
            let map = try XCTUnwrap(clip.timeMap)
            let submap = try XCTUnwrap(result.timeMap)
            for tick in submap.timelineStart..<submap.timelineEnd {
                XCTAssertEqual(submap.sourceSample(atTimelineTick: tick), map.sourceSample(atTimelineTick: tick))
            }
        }
    }
}
