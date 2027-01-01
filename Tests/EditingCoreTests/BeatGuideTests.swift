// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class BeatGuideTests: XCTestCase {
    private func analysis(_ times: [Double], strength: Double = 0.8,
                          bpm: Double? = nil) -> BeatAnalysis {
        BeatAnalysis(markers: times.map { BeatMarker(time: $0, strength: strength) },
                     estimatedBPM: bpm)
    }

    private func clip(start: Int64 = 0, duration: Int64 = 1200, sourceStart: Int64 = 0,
                      reversed: Bool = false) -> Clip {
        Clip(assetID: UUID(), sourceStartTicks: sourceStart, sourceDurationTicks: duration,
             timelineStartTicks: start, reversed: reversed)
    }

    func testTrimmedSourceProjectionUsesRelativeTimeWithoutDoubleOffsetAndDeduplicates() throws {
        let c = clip(start: 900, duration: 1200, sourceStart: 2700)
        let a = analysis([1, 0.5001, 0, 0.4999, 1.9999, 2, 0.5], bpm: 120)
        let guide = try XCTUnwrap(BeatGuide(analysis: a, sourceClip: c))
        XCTAssertEqual(guide.sourceClip, c)
        XCTAssertEqual(guide.timelineTicks, [900, 1200, 1500])
        XCTAssertEqual(guide.estimatedBPM, 120)
    }

    func testNearestOnlyReturnsStrictInteriorOfDifferentTargetAndTiesEarlier() throws {
        let source = clip(start: 100, duration: 401)
        let times = [0, 100, 200, 300, 400].map { Double($0) / Double(Project.timescale) }
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis(times), sourceClip: source))
        XCTAssertEqual(guide.timelineTicks, [100, 200, 300, 400, 500])
        let target = clip(start: 200, duration: 200, reversed: true)
        XCTAssertNotEqual(target.assetID, source.assetID)
        XCTAssertEqual(guide.nearest(to: 200, within: 100, inside: target), 300)
        XCTAssertEqual(guide.nearest(to: 400, within: 100, inside: target), 300)
        XCTAssertNil(guide.nearest(to: 350, within: 49, inside: target))
        XCTAssertEqual(guide.nearest(to: 350, within: 50, inside: target), 300)
        XCTAssertNil(guide.nearest(to: 200, within: 0, inside: target))
        XCTAssertNil(guide.nearest(to: 400, within: 0, inside: target))

        let wider = clip(start: 100, duration: 400)
        XCTAssertEqual(guide.nearest(to: 250, within: 50, inside: wider), 200)
        XCTAssertEqual(guide.nearest(to: 300, within: 0, inside: wider), 300)
        XCTAssertNil(guide.nearest(to: 99, within: 1000, inside: clip(start: 990, duration: 1)))
    }

    func testMarkerStripUsesOutputClockAndExactCutAdmission() throws {
        var slow = clip(duration: 1800)
        slow.playbackSpeed = .half
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis([0, 0.5, 2.25]), sourceClip: slow))
        XCTAssertEqual(guide.timelineTicks, [0, 600, 2700])
        XCTAssertEqual(try XCTUnwrap(guide.fraction(of: 2700)), 0.75, accuracy: 1e-12)
        XCTAssertNil(guide.fraction(of: 3600))
        var fast = clip(duration: 1800)
        fast.playbackSpeed = .double
        let fastGuide = try XCTUnwrap(BeatGuide(analysis: analysis([0, 2.25]), sourceClip: fast))
        XCTAssertEqual(fastGuide.timelineTicks, [0, 675])
        XCTAssertEqual(try XCTUnwrap(fastGuide.fraction(of: 675)), 0.75, accuracy: 1e-12)
        let source = clip(duration: 9)
        let measured = try XCTUnwrap(BeatGuide(analysis: analysis([0, 1.0/600, 2.0/600, 4.0/600]), sourceClip: source))
        var target = clip(duration: 2); target.playbackSpeed = .half
        XCTAssertEqual(Array(measured.markers(inside: target)), [1,2])
        XCTAssertFalse(measured.permitsCut(at: 1, inside: target))
        XCTAssertTrue(measured.permitsCut(at: 2, inside: target))
        XCTAssertFalse(measured.permitsCut(at: 3, inside: target))
        XCTAssertFalse(measured.permitsCut(at: 4, inside: target))
    }

    func testNearestCuttableRetainsObservedMarkersAndSkipsIncompatibleSpeedGrid() throws {
        var source = clip(start: 2, duration: 1200)
        source.playbackSpeed = .double
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis([1, 972.0/600]), sourceClip: source))
        XCTAssertEqual(guide.timelineTicks, [302, 488])
        var target = clip(duration: 200)
        target.playbackSpeed = .quarter
        XCTAssertEqual(guide.nearest(to: 390, within: 120, inside: target), 302)
        XCTAssertFalse(guide.permitsCut(at: 302, inside: target))
        XCTAssertTrue(guide.permitsCut(at: 488, inside: target))
        XCTAssertEqual(guide.nearestCuttable(to: 390, within: 120, inside: target), 488)
        XCTAssertNil(guide.nearestCuttable(to: 390, within: 97, inside: target))
        XCTAssertNil(guide.nearestCuttable(to: 302, within: 0, inside: target))
        XCTAssertEqual(guide.nearestCuttable(to: 488, within: 0, inside: target), 488)
        XCTAssertNil(guide.nearestCuttable(to: -1, within: Int64.max, inside: target))
        XCTAssertNil(guide.nearestCuttable(to: 390, within: -1, inside: target))

        let tie = try XCTUnwrap(BeatGuide(analysis: analysis([304.0/600, 488.0/600]), sourceClip: clip()))
        XCTAssertEqual(tie.nearestCuttable(to: 396, within: 92, inside: target), 304)
        XCTAssertNil(tie.nearestCuttable(to: 396, within: 91, inside: target))
        let bounds = try XCTUnwrap(BeatGuide(analysis: analysis([0, 4.0/600, 8.0/600]), sourceClip: clip()))
        var short = clip(duration: 2);short.playbackSpeed = .quarter
        XCTAssertEqual(bounds.nearestCuttable(to: 8, within: 4, inside: short), 4)
    }

    func testCuttableBeatSplitsOnceAndPreservesAudioAndUndo() throws {
        let audio=MediaAsset(filename:"rhythm.wav",kind:.audio,durationTicks:1200)
        let video=MediaAsset(filename:"picture.mov",kind:.video,durationTicks:200)
        var source=Clip(assetID:audio.id,sourceDurationTicks:1200,timelineStartTicks:2,track:1)
        source.playbackSpeed = .double
        var target=Clip(assetID:video.id,sourceDurationTicks:200)
        target.playbackSpeed = .quarter
        let guide=try XCTUnwrap(BeatGuide(analysis:analysis([1,972.0/600]),sourceClip:source))
        let original=Project(assets:[audio,video],clips:[source,target])
        var history=try ProjectHistory(original)
        XCTAssertNil(guide.nearestCuttable(to:390,within:97,inside:target))
        XCTAssertEqual(history.current,original)
        let chosen=try XCTUnwrap(guide.nearestCuttable(to:390,within:120,inside:target))
        try history.edit { value in _ = try value.split(clipID:target.id,atTimelineTick:chosen) }
        XCTAssertEqual(chosen,488)
        let pieces=history.current.clips.filter { $0.assetID==video.id }.sorted {$0.timelineStartTicks<$1.timelineStartTicks}
        XCTAssertEqual(pieces.map(\.timelineStartTicks),[0,488])
        XCTAssertEqual(pieces.map(\.sourceDurationTicks),[122,78])
        XCTAssertTrue(history.current.clips.contains(source))
        let edited=history.current
        history.undo(); XCTAssertEqual(history.current,original)
        history.redo(); XCTAssertEqual(history.current,edited)
    }

    func testCuttableNeighborMatchesEnumerationAcrossSpeedGrids() throws {
        let ticks:[Int64]=[2,3,5,8,13,17,18,19,25,30]
        let guide=try XCTUnwrap(BeatGuide(analysis:analysis(ticks.map{Double($0)/600}),sourceClip:clip(duration:31)))
        for speed:PlaybackSpeed? in [nil,.quarter,.half,.double,.quadruple] {
            for origin in Int64(0)...12 {
                var target=clip(start:origin,duration:12)
                target.playbackSpeed=speed
                for query in Int64(0)...40 {
                    for radius in [Int64(0),1,3,20,Int64.max] {
                        let expected=ticks.filter { abs($0-query)<=radius && guide.permitsCut(at:$0,inside:target) }
                            .min { a,b in abs(a-query)==abs(b-query) ? a<b : abs(a-query)<abs(b-query) }
                        XCTAssertEqual(guide.nearestCuttable(to:query,within:radius,inside:target),expected)
                    }
                }
            }
        }
    }

    func testPreviousNextAreStrictAndSafeAtInt64Extremes() throws {
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis([0, 0.5, 1]), sourceClip: clip(start: 15)))
        XCTAssertEqual(guide.timelineTicks, [15, 315, 615])
        XCTAssertEqual(guide.previous(before: 315), 15)
        XCTAssertEqual(guide.next(after: 315), 615)
        XCTAssertEqual(guide.previous(before: 316), 315)
        XCTAssertEqual(guide.next(after: 314), 315)
        XCTAssertNil(guide.previous(before: 15))
        XCTAssertNil(guide.next(after: 615))
        XCTAssertNil(guide.previous(before: Int64.min))
        XCTAssertEqual(guide.next(after: Int64.min), 15)
        XCTAssertEqual(guide.previous(before: Int64.max), 615)
        XCTAssertNil(guide.next(after: Int64.max))
    }

    func testLargeTimelineOriginKeepsSingleTickPrecisionAndCheckedEndpoint() throws {
        let origin = Int64.max - 1000
        let source = clip(start: origin, duration: 1000, sourceStart: origin)
        let times = [0.0, 1.0 / 600.0, 2.0 / 600.0, 999.0 / 600.0, 1000.0 / 600.0]
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis(times), sourceClip: source))
        // Converting an absolute origin to Double before addition loses all
        // these adjacent ticks near Int64.max.
        XCTAssertEqual(guide.timelineTicks, [origin, origin + 1, origin + 2, Int64.max - 1])
        XCTAssertEqual(guide.nearest(to: 0, within: Int64.max, inside: source), origin + 1)
        XCTAssertEqual(guide.nearest(to: Int64.max, within: 1, inside: source), Int64.max - 1)
        XCTAssertNil(guide.nearest(to: Int64.max, within: 0, inside: source))
        XCTAssertNil(guide.nearest(to: Int64.min, within: Int64.max, inside: source))
        XCTAssertNil(guide.nearest(to: origin, within: -1, inside: source))
    }

    func testInvalidSourceAndTargetRangesReturnNilNotTraps() throws {
        let good = clip()
        var negativeTrack = good
        negativeTrack.track = -1
        let malformed = [
            clip(start: -1), clip(duration: 0), clip(duration: Int64.min),
            clip(sourceStart: -1), clip(start: Int64.max - 1, duration: 2),
            clip(duration: 2, sourceStart: Int64.max - 1), negativeTrack
        ]
        let a = analysis([0.5])
        let guide = try XCTUnwrap(BeatGuide(analysis: a, sourceClip: good))
        for bad in malformed {
            XCTAssertNil(BeatGuide(analysis: a, sourceClip: bad))
            XCTAssertNil(guide.nearest(to: 300, within: Int64.max, inside: bad))
        }
        XCTAssertNil(BeatGuide(analysis: a, sourceClip: clip(reversed: true)))
    }

    func testInvalidAnalysisValuesRejectedWithoutSynthesizingMarkers() throws {
        let c = clip()
        for time in [Double.nan, .infinity, -.infinity, -0.0001, 2.0.nextUp, 2.0001, 3, .greatestFiniteMagnitude] {
            XCTAssertNil(BeatGuide(analysis: analysis([0.5, time]), sourceClip: c))
        }
        for strength in [Double.nan, .infinity, -0.01, 1.01] {
            XCTAssertNil(BeatGuide(analysis: analysis([0.5], strength: strength), sourceClip: c))
        }
        for bpm in [Double.nan, .infinity, -1, 0] {
            XCTAssertNil(BeatGuide(analysis: analysis([0.5], bpm: bpm), sourceClip: c))
        }
        let extremeTime = Double(Int64.max) / Double(Project.timescale)
        let extreme = clip(duration: Int64.max)
        let endpoint = try XCTUnwrap(BeatGuide(analysis: analysis([extremeTime]), sourceClip: extreme))
        XCTAssertTrue(endpoint.timelineTicks.isEmpty)
        XCTAssertNil(BeatGuide(analysis: analysis([extremeTime.nextUp]), sourceClip: extreme))
        let empty = try XCTUnwrap(BeatGuide(analysis: analysis([]), sourceClip: c))
        XCTAssertEqual(empty.timelineTicks, [])
        XCTAssertNil(empty.estimatedBPM)
        XCTAssertNil(empty.nearest(to: 300, within: Int64.max, inside: c))
        XCTAssertNil(empty.previous(before: 600))
        XCTAssertNil(empty.next(after: 0))
    }

    func testSnapshotDetectsTrimAndDeletionButNotUnrelatedSplit() throws {
        let audio = MediaAsset(filename: "beat.m4a", kind: .audio, durationTicks: 2000)
        let video = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 600)
        let source = Clip(assetID: audio.id, sourceStartTicks: 300, sourceDurationTicks: 1200,
                          timelineStartTicks: 0, track: 1)
        let target = Clip(assetID: video.id, sourceDurationTicks: 600)
        var p = Project(assets: [audio, video], clips: [source, target])
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis([0.5]), sourceClip: source))
        XCTAssertTrue(p.clips.contains(guide.sourceClip))
        try p.split(clipID: target.id, atTimelineTick: 300)
        XCTAssertTrue(p.clips.contains(guide.sourceClip))
        try p.trim(clipID: source.id, sourceStartTicks: 301, sourceDurationTicks: 1199)
        XCTAssertFalse(p.clips.contains(guide.sourceClip))
        XCTAssertEqual(guide.sourceClip, source)

        let sourceIndex = try XCTUnwrap(p.clips.firstIndex(where: { $0.id == source.id }))
        p.clips[sourceIndex] = source
        XCTAssertTrue(p.clips.contains(guide.sourceClip))
        _ = try p.duplicate(clipID: source.id)
        try p.delete(clipID: source.id)
        // The surviving duplicate references the same asset and interval but
        // its clip identity and timeline position differ.
        XCTAssertFalse(p.clips.contains(guide.sourceClip))
    }

    func testBinaryNearestMatchesEnumeratedCandidatesAcrossTargetsAndQueries() throws {
        let ticks: [Int64] = [2, 3, 5, 8, 13, 17, 18, 19, 25, 30]
        let source = clip(start: 0, duration: 31)
        let a = analysis(ticks.reversed().map { Double($0) / Double(Project.timescale) })
        let guide = try XCTUnwrap(BeatGuide(analysis: a, sourceClip: source))
        XCTAssertEqual(guide.timelineTicks, ticks)
        for start in Int64(0)...30 {
            for length in Int64(1)...10 {
                let target = clip(start: start, duration: length)
                for q in Int64(0)...40 {
                    for radius in [Int64(0), 1, 3, 20] {
                        let expected = ticks.filter {
                            $0 > start && $0 < start + length && abs($0 - q) <= radius
                        }.min { x, y in
                            let dx = abs(x - q), dy = abs(y - q)
                            return dx == dy ? x < y : dx < dy
                        }
                        XCTAssertEqual(guide.nearest(to: q, within: radius, inside: target), expected)
                    }
                }
            }
        }
    }
}
