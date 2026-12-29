import Foundation
import XCTest
@testable import EditingCore

final class TimelinePresentationIndexTests: XCTestCase {
    func testHalfOpenQueriesAndRealGaps() throws {
        let id = UUID()
        let clips = [Clip(assetID: id, sourceDurationTicks: 60, timelineStartTicks: 80),
                     Clip(assetID: id, sourceDurationTicks: 50, timelineStartTicks: 10),
                     Clip(assetID: id, sourceDurationTicks: 40, track: 7)]
        let index = TimelinePresentationIndex(Project(clips: clips))
        XCTAssertEqual(index.duration, 140)
        XCTAssertEqual(index.lanes.map(\.track), [0, 7])
        let first = index.lanes[0]
        XCTAssertEqual(first.gaps.map(\.range), [0..<10, 60..<80])
        XCTAssertEqual(index.lanes[1].gaps.map(\.range), [40..<140])
        XCTAssertTrue(first.entries(in: 60..<80).isEmpty)
        XCTAssertTrue(first.entries(in: 50..<50).isEmpty)
        XCTAssertEqual(first.entries(in: 59..<81).map(\.id), [clips[1].id, clips[0].id])
        XCTAssertEqual(index.adjacent(to: 40, forward: true), 60)
        XCTAssertEqual(index.adjacent(to: 40, forward: false), 10)
        XCTAssertNil(index.adjacent(to: 140, forward: true))
        XCTAssertNil(index.adjacent(to: 0, forward: false))
    }

    func testTimeMapAndRebuildFromEditedProject() throws {
        let media = MediaAsset(filename: "voice.m4a", kind: .audio, durationTicks: 1_000)
        let clip = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 120)
        var project = Project(assets: [media], clips: [clip])
        let first = TimelinePresentationIndex(project)
        project.clips[0].timelineStartTicks = 220
        project.assets[0].filename = "replacement.m4a"
        let second = TimelinePresentationIndex(project)
        XCTAssertEqual(first[clip.id]?.range, 120..<720)
        XCTAssertEqual(second[clip.id]?.range, 220..<820)
        XCTAssertEqual(first.assets[media.id]?.filename, "voice.m4a")
        XCTAssertEqual(second.assets[media.id]?.filename, "replacement.m4a")
        XCTAssertEqual(second.lanes[0].kinds, ["audio"])
        XCTAssertTrue(second.lanes[0].gaps(in: 220..<250).isEmpty)
        project.clips[0].timelineStartTicks = .max
        XCTAssertTrue(TimelinePresentationIndex(project).lanes.isEmpty)
        XCTAssertTrue(TimelinePresentationIndex(Project()).cuts.isEmpty)
    }

    func testFractionalAndNegativeWindowsAndZoomAnchors() throws {
        let v = try XCTUnwrap(TimelineViewport(durationTicks: 1_000, viewportWidth: 250, zoom: 4))
        let plan = TimelineNavigationPlan.self
        XCTAssertEqual(plan.covering(v, left: 2.8, right: 3.2), 2..<4)
        XCTAssertEqual(plan.covering(v, left: -1, right: 1.0), 0..<1)
        XCTAssertTrue(plan.covering(v, left: .nan, right: 3).isEmpty)
        XCTAssertTrue(plan.covering(v, left: 10, right: 3).isEmpty)
        XCTAssertEqual(plan.focus(20..<21, duration: 1_000), 64)
        XCTAssertEqual(plan.focus(10..<110, duration: 1_000), 10)
        XCTAssertEqual(plan.focus(10..<10, duration: 1_000), 1)
        XCTAssertEqual(plan.offset(viewport: v, tick: 500), 375)
        XCTAssertEqual(plan.offset(viewport: v, tick: 500, anchor: 0.25), 437.5)
        XCTAssertEqual(plan.offset(viewport: v, tick: 999), 750)
        XCTAssertEqual(plan.offset(viewport: v, tick: -1), 0)
    }

    func testGridAndEdges() {
        let plan = TimelineNavigationPlan.self
        XCTAssertEqual(plan.stepTicks, 20)
        XCTAssertEqual(plan.step(from: 40, forward: true, duration: 100), 60)
        XCTAssertEqual(plan.step(from: 40, forward: false, duration: 100), 20)
        XCTAssertEqual(plan.step(from: 23, forward: false, duration: 100), 20)
        XCTAssertEqual(plan.step(from: 23, forward: true, duration: 100), 40)
        XCTAssertEqual(plan.step(from: 60, forward: true, duration: 61), 61)
        XCTAssertEqual(plan.step(from: 61, forward: false, duration: 61), 60)
        XCTAssertEqual(plan.step(from: .max, forward: true, duration: .max), .max)
        XCTAssertEqual(plan.step(from: .min, forward: false, duration: .max), 0)
    }

    func testVisibleRangeAgainstFullScan() {
        let asset = MediaAsset(filename: "fixture.mov", kind: .video, durationTicks: 600)
        var clips: [Clip] = []
        for n in 0..<8_192 {
            let start = Int64(n / 4) * 90
            clips.append(Clip(assetID: asset.id, sourceDurationTicks: 60 + Int64(n % 4),
                              timelineStartTicks: start, track: n % 4))
        }
        let project = Project(assets: [asset], clips: clips)
        let start = DispatchTime.now().uptimeNanoseconds
        let index = TimelinePresentationIndex(project)
        let build = DispatchTime.now().uptimeNanoseconds - start
        let sorted = clips.sorted {
            $0.track == $1.track ? $0.timelineStartTicks < $1.timelineStartTicks : $0.track < $1.track
        }
        var slow: [UInt64] = [], fast: [UInt64] = []
        #if DEBUG
        let samples = 12
        #else
        let samples = 240
        #endif
        for n in 0..<samples {
            let tick = Int64((n * 7_919) % 184_320)
            let window = tick..<(tick + 2_880)
            let a = DispatchTime.now().uptimeNanoseconds
            let expected = sorted.compactMap { clip -> UUID? in
                guard let end = clip.timeMap?.timelineEnd, end > window.lowerBound,
                      clip.timelineStartTicks < window.upperBound else { return nil }
                return clip.id
            }
            let b = DispatchTime.now().uptimeNanoseconds
            let actual = index.lanes.flatMap { $0.entries(in: window).map(\.id) }
            let c = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(actual, expected)
            slow.append(b - a)
            fast.append(c - b)
        }
        func percentiles(_ times: [UInt64]) -> [Double] {
            let sorted = times.sorted()
            return [50, 95, 99].map { Double(sorted[(times.count * $0 - 1) / 100]) / 1e6 }
        }
        print("8192 clips, \(samples) queries, ms p50/p95/p99 full \(percentiles(slow)) indexed \(percentiles(fast)) build \(Double(build) / 1e6)")
    }
}
