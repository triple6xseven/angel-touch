// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class TimelineFindTests: XCTestCase {
    private func index(_ media: [MediaAsset], _ clips: [Clip]) throws -> TimelinePresentationIndex {
        let project = Project(assets: media, clips: clips)
        try project.validate()
        return TimelinePresentationIndex(project)
    }

    func testMatchUsesAssetIdentityAndHalfOpenSamples() throws {
        let a = MediaAsset(filename: "Shot.mov", kind: .video, durationTicks: 1_200)
        let different = MediaAsset(filename: a.filename, kind: .video, durationTicks: 1_200)
        let first = Clip(assetID: a.id, sourceDurationTicks: 300)
        let second = Clip(assetID: a.id, sourceStartTicks: 300, sourceDurationTicks: 300,
                          timelineStartTicks: 300)
        let backward = Clip(assetID: a.id, sourceDurationTicks: 600, timelineStartTicks: 1_200, reversed: true)
        let other = Clip(assetID: different.id, sourceDurationTicks: 600, track: 1)
        let timeline = try index([a, different], [backward, second, first, other])
        var query = TimelineFind.Query(scope: .match)
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: first.id, current: 300).hits.isEmpty)
        let results = TimelineFind.run(query, in: timeline, selectedID: second.id, current: 300)
        XCTAssertEqual(results.hits.map(\.clipID), [second.id, backward.id])
        XCTAssertEqual(results.hits.map(\.tick), [300, 1_499])
        XCTAssertEqual(results.hits.map(\.sourceTick), [300, 300])
        query.sourceTick = 599
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: first.id, current: 750).hits.map(\.tick),
                       [599, 1_200])
        query.sourceTick = 600
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: first.id, current: 750).hits.isEmpty)
        query.sourceTick = -1
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: first.id, current: 0).hits.isEmpty)
        query.scope = .sameFile
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: first.id, current: 750).hits.map(\.clipID),
                       [first.id, second.id, backward.id])
        query.scope = .atPlayhead
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: nil, current: 300).hits.map(\.clipID),
                       [second.id, other.id])
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: timeline.duration).hits.isEmpty)
    }

    func testRetimingNeverOffersAFalseMatchAndKeepsCurrentSlowSample() throws {
        let media = MediaAsset(filename: "Repeat.mov", kind: .video, durationTicks: 600)
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 600))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 150))
        let plan = try XCTUnwrap(VelocityPlan(pieces: [slow, fast]))
        let normal = Clip(assetID: media.id, sourceDurationTicks: 600)
        let ramp = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 600, velocityPlan: plan)
        let repeatSlow = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 1_500, playbackSpeed: .half)
        let timeline = try index([media], [ramp, normal, repeatSlow])
        let query = TimelineFind.Query(scope: .match)
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: normal.id, current: 300).hits.map(\.tick),
                       [300, 1_200, 2_100])
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: normal.id, current: 301).hits.map(\.tick),
                       [301, 2_102])
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: ramp.id, current: 601).hits.map(\.tick),
                       [0, 601, 1_500])
        for tick in 0..<600 {
            let hits = TimelineFind.run(query, in: timeline, selectedID: normal.id, current: Int64(tick)).hits
            for hit in hits {
                let map = try XCTUnwrap(timeline[hit.clipID]?.clip.timeMap)
                XCTAssertEqual(map.sourceSample(atTimelineTick: hit.tick), Int64(tick))
            }
        }
    }

    func testCaptionsFollowTrimSplitRepeatAndVelocityAndSkipCollapsedCues() throws {
        let words = [
            CaptionCue(startTicks: 10, durationTicks: 25, text: "offscreen"),
            CaptionCue(startTicks: 50, durationTicks: 100, text: "ONE\nmore"),
            CaptionCue(startTicks: 400, durationTicks: 1, text: "one tick"),
            CaptionCue(startTicks: 450, durationTicks: 60, text: "One more"),
            CaptionCue(startTicks: 700, durationTicks: 80, text: "offscreen")
        ]
        let asset = MediaAsset(filename: "Captions.mov", kind: .video, durationTicks: 800, captionCues: words)
        let piece1 = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 600))
        let piece2 = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 150))
        let ramp = try XCTUnwrap(VelocityPlan(pieces: [piece1, piece2]))
        let a = Clip(assetID: asset.id, sourceStartTicks: 100, sourceDurationTicks: 600,
                     timelineStartTicks: 60, velocityPlan: ramp)
        let b = Clip(assetID: asset.id, sourceStartTicks: 100, sourceDurationTicks: 50,
                     timelineStartTicks: 900)
        let timeline = try index([asset], [a, b])
        var query = TimelineFind.Query(text: "  one   more ")
        let hits = TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits
        XCTAssertEqual(hits.map(\.tick), [60, 685, 900])
        XCTAssertEqual(hits.map(\.sourceTick), [100, 450, 100])
        XCTAssertEqual(Set(hits.map(\.id)).count, 3)
        query.text = "offscreen"
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.isEmpty)
        query.text = "one tick"
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.isEmpty)
        query = TimelineFind.Query(scope: .atPlayhead, feature: .captions)
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 160).hits.isEmpty)
        query = TimelineFind.Query(text: "captions", feature: .captions)
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.isEmpty)
        query = TimelineFind.Query(scope: .match, feature: .captions)
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: a.id, current: 70).hits.map(\.tick),
                       [70, 905])
    }

    func testTrackKindAndEffectFiltersCombineWithFilename() throws {
        let video = MediaAsset(filename: "Café.mov", kind: .video, durationTicks: 600)
        let audio = MediaAsset(filename: "Cafe.wav", kind: .audio, durationTicks: 600)
        let effect = try XCTUnwrap(TimedPictureEffect(style: .rgbSplit, intensityPercent: 50, envelope: .steady,
                                                      sourceStart: 0, sourceDuration: 600))
        let clip = Clip(assetID: video.id, sourceDurationTicks: 600, pictureEffect: effect)
        let voice = Clip(assetID: audio.id, sourceDurationTicks: 600, track: 2)
        let timeline = try index([audio, video], [voice, clip])
        var query = TimelineFind.Query(text: "CAFE")
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.map(\.clipID),
                       [clip.id, voice.id])
        query.feature = .effects
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.map(\.clipID), [clip.id])
        query.track = 2
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.isEmpty)
        query.feature = .all
        query.kind = .audio
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.map(\.clipID), [voice.id])
        query.kind = .image
        XCTAssertTrue(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.isEmpty)
        query = TimelineFind.Query(text: "rgb split")
        XCTAssertEqual(TimelineFind.run(query, in: timeline, selectedID: nil, current: 0).hits.map(\.clipID), [clip.id])
    }

    func testBoundsCaptionExpansionAndExtremePlayheads() throws {
        let cues = (0..<CaptionCue.maximumCountPerAsset).map {
            CaptionCue(startTicks: Int64($0), durationTicks: 1, text: "Repeat")
        }
        let asset = MediaAsset(filename: "audio.m4a", kind: .audio,
                               durationTicks: Int64(cues.count), captionCues: cues)
        let first = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        let second = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks, track: 1)
        let timeline = try index([asset], [first, second])
        let results = TimelineFind.run(.init(text: "repeat"), in: timeline, selectedID: nil, current: 0)
        XCTAssertTrue(results.truncated)
        XCTAssertEqual(results.hits.count, TimelineFind.captionLimit)
        for t in [Int64.min, Int64.max] {
            let at = TimelineFind.run(.init(scope: .atPlayhead), in: timeline, selectedID: nil, current: t)
            XCTAssertTrue(at.hits.isEmpty)
        }
    }
}
