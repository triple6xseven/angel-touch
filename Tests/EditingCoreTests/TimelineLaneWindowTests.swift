// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class TimelineLaneWindowTests: XCTestCase {
    func testFitCollapsesThousandsOfNarrowViewsAndPreservesCuts() throws {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 20)
        let clips = (0..<8_192).map {
            Clip(assetID: asset.id, sourceDurationTicks: 20, timelineStartTicks: Int64($0) * 21)
        }
        let index = TimelinePresentationIndex(Project(assets: [asset], clips: clips))
        let lane = try XCTUnwrap(index.lanes.first)
        let view = try XCTUnwrap(TimelineViewport(durationTicks: index.duration, viewportWidth: 320, zoom: 1))
        let layout = TimelineLaneWindow(lane, viewport: view, lower: 0, upper: 320)
        XCTAssertEqual(layout.narrow.count, clips.count)
        XCTAssertTrue(layout.blocks.isEmpty)
        XCTAssertTrue(layout.gaps.isEmpty)
        XCTAssertEqual(layout.narrow.first?.id, clips.first?.id)
        XCTAssertEqual(layout.narrow.last?.id, clips.last?.id)
        for offset in [0, 1, 127, 2_000, 8_191] {
            let item = clips[offset]
            let a = view.x(forTick: item.timelineStartTicks)
            let b = view.x(forTick: item.timelineStartTicks + 20)
            XCTAssertEqual(lane.entry(atX: a, in: view)?.id, item.id)
            XCTAssertEqual(lane.entry(atX: b.nextDown, in: view)?.id, item.id)
            XCTAssertNil(lane.entry(atX: b, in: view))
        }
        XCTAssertNil(lane.entry(atX: -.infinity, in: view))
        XCTAssertNil(lane.entry(atX: .nan, in: view))
        XCTAssertNil(lane.entry(atX: 321, in: view))
    }

    func testMixedWidthsArePartitionedUsingTheWholeClipAndExactVisibleEdges() throws {
        let source = MediaAsset(filename: "voice.m4a", kind: .audio, durationTicks: 100)
        let clips = [Clip(assetID: source.id, sourceDurationTicks: 7),
                     Clip(assetID: source.id, sourceDurationTicks: 8, timelineStartTicks: 20),
                     Clip(assetID: source.id, sourceDurationTicks: 50, timelineStartTicks: 50)]
        let project = Project(assets: [source], clips: clips)
        let lane = try XCTUnwrap(TimelinePresentationIndex(project).lanes.first)
        let viewport = try XCTUnwrap(TimelineViewport(durationTicks: 100, viewportWidth: 100, zoom: 1))
        let visible = TimelineLaneWindow(lane, viewport: viewport, lower: 1, upper: 51)
        XCTAssertEqual(visible.narrow.map(\.id), [clips[0].id])
        XCTAssertEqual(visible.narrow[0].left, 1)
        XCTAssertEqual(visible.narrow[0].right, 7, accuracy: 1e-8)
        XCTAssertEqual(visible.blocks.map(\.id), [clips[1].id, clips[2].id])
        XCTAssertEqual(visible.gaps.map(\.range), [7..<20, 28..<50])
        let justGap = TimelineLaneWindow(lane, viewport: viewport, lower: 28.1, upper: 50)
        XCTAssertEqual(justGap.gaps.map(\.range), [28..<50])
        XCTAssertTrue(justGap.blocks.isEmpty)
        XCTAssertTrue(justGap.narrow.isEmpty)
    }

    func testEightPointThresholdDoesNotDependOnAbsolutePosition() throws {
        let media = MediaAsset(filename: "edge.mov", kind: .video, durationTicks: 10)
        let clips = [(0, 7), (15, 8), (49, 8), (92, 8)].map { start, length in
            Clip(assetID: media.id, sourceDurationTicks: Int64(length), timelineStartTicks: Int64(start))
        }
        let index = TimelinePresentationIndex(Project(assets: [media], clips: clips))
        let lane = try XCTUnwrap(index.lanes.first)
        let view = try XCTUnwrap(TimelineViewport(durationTicks: index.duration, viewportWidth: 100, zoom: 1))
        let all = TimelineLaneWindow(lane, viewport: view, lower: 0, upper: 100)
        XCTAssertEqual(all.blocks.map(\.id), Array(clips.dropFirst()).map(\.id))
        XCTAssertTrue(all.gaps.contains { $0.range == 7..<15 })
        let partiallyHidden = TimelineLaneWindow(lane, viewport: view, lower: 7.01, upper: 100)
        XCTAssertFalse(partiallyHidden.gaps.contains { $0.range == 7..<15 })
    }

    func testRulerUsesAPointRadiusBeforeQuantizingToTicks() throws {
        let source = MediaAsset(filename: "long.mov", kind: .video, durationTicks: 6_000)
        let project = Project(assets: [source], clips: [Clip(assetID: source.id, sourceDurationTicks: 6_000)])
        let viewport = try XCTUnwrap(TimelineViewport(durationTicks: 6_000, viewportWidth: 300, zoom: 64))
        var session = TimelineEditSession()
        session.reconcile(with: project)
        session.snapEnabled = true
        // At this zoom rounding both the position and radius loses the edge.
        XCTAssertEqual(viewport.tick(atX: 10.4), viewport.tick(atX: 9))
        for x in [8.99, 9.0, 9.01, 10.4] {
            let tick = session.snap(atX: x, in: viewport, cuts: [0, 6_000], playhead: 400, radius: 9)
            XCTAssertEqual(tick, x <= 9 ? 0 : viewport.tick(atX: x))
            XCTAssertEqual(session.lastSnap?.kind, x <= 9 ? .cut : nil)
        }
        try session.addMarker(at: 200, color: .gold, note: "A")
        let marker = try XCTUnwrap(session.markers.first)
        XCTAssertEqual(session.snap(atX: 640, in: viewport, cuts: [200], playhead: 200, radius: 9), 200)
        XCTAssertEqual(session.lastSnap?.kind, .marker(marker.id))
        XCTAssertEqual(session.snap(atX: 640, in: viewport, cuts: [200], playhead: 200, radius: -.infinity), 200)
        XCTAssertNil(session.lastSnap)
        session.snapEnabled = false
        XCTAssertEqual(session.snap(atX: 9, in: viewport, cuts: [0], playhead: 0, radius: 9), 3)
        XCTAssertNil(session.lastSnap)
    }
}
