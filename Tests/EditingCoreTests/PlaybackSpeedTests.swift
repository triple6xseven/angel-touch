import Foundation
import XCTest
@testable import EditingCore

final class PlaybackSpeedTests: XCTestCase {
    private func fixture() -> (Project, Clip, Clip, Clip) {
        let asset = MediaAsset(filename: "clip.mov", kind: .video, durationTicks: 4800,
                               captionCues: [.init(startTicks: 600, durationTicks: 600, text: "Alpha")])
        let first = Clip(assetID: asset.id, sourceStartTicks: 0, sourceDurationTicks: 1200, timelineStartTicks: 300)
        let next = Clip(assetID: asset.id, sourceStartTicks: 1200, sourceDurationTicks: 600, timelineStartTicks: 1800)
        let other = Clip(assetID: asset.id, sourceDurationTicks: 1200, timelineStartTicks: 300, track: 1)
        return (.init(assets: [asset], clips: [first, next, other]), first, next, other)
    }

    func testRateChangeRipplesOnlySameLaneAndKeepsSourceAnchors() throws {
        var (p, shot, _, other) = fixture()
        try p.setMotion(clipID: shot.id, preset: .pushIn)
        try p.setAudioEnvelope(clipID: shot.id, gainPercent: 50, fadeInTicks: 300, fadeOutTicks: 300)
        let original = p
        for speed in PlaybackSpeed.allCases {
            p = original
            try p.setPlaybackSpeed(clipID: shot.id, speed: speed)
            let duration = try XCTUnwrap(speed.duration(forSourceTicks: 1200))
            XCTAssertEqual(p.clips[0].timelineDurationTicks, duration)
            XCTAssertEqual(p.clips[1].timelineStartTicks, 600 + duration)
            XCTAssertEqual(p.clips[2], other)
            XCTAssertEqual(p.clips[0].audioEnvelope, original.clips[0].audioEnvelope)
            XCTAssertEqual(p.clips[0].motion, original.clips[0].motion)
            XCTAssertEqual(p.assets, original.assets)
            let before = try XCTUnwrap(MotionPath(clip: original.clips[0]))
            let after = try XCTUnwrap(MotionPath(clip: p.clips[0]))
            XCTAssertEqual(before.pose(elapsedTicks: 600), after.pose(elapsedTicks: Double(duration) / 2))
            try p.setPlaybackSpeed(clipID: shot.id, speed: nil)
            XCTAssertEqual(p, original)
        }
    }

    func testSplitTrimAndGapRetainExactClock() throws {
        var (p, shot, _, _) = fixture()
        try p.setPlaybackSpeed(clipID: shot.id, speed: .half)
        let original = try XCTUnwrap(p.clips[0].timeMap)
        let before = p
        XCTAssertThrowsError(try p.split(clipID: shot.id, atTimelineTick: 301))
        XCTAssertEqual(p, before)
        let right = try p.split(clipID: shot.id, atTimelineTick: 900)
        try p.validate()
        for clip in p.clips.prefix(2) {
            let map = try XCTUnwrap(clip.timeMap)
            for tick in map.timelineStart..<map.timelineEnd {
                XCTAssertEqual(map.sourceSample(atTimelineTick: tick), original.sourceSample(atTimelineTick: tick))
            }
        }
        try p.trim(clipID: right, sourceStartTicks: 400, sourceDurationTicks: 500)
        XCTAssertEqual(p.clips[1].timelineStartTicks, 1100)
        XCTAssertEqual(p.clips[1].timelineDurationTicks, 1000)
        try p.rippleTrim(clipID: right, sourceStartTicks: 400, sourceDurationTicks: 600)
        XCTAssertEqual(p.clips[2].timelineStartTicks, 3200)
        try p.validate()
    }

    func testSpeedCaptionAndBeatProjection() throws {
        var (p, shot, _, _) = fixture()
        p.clips.removeLast()
        try p.setPlaybackSpeed(clipID: shot.id, speed: .double)
        let cue = try XCTUnwrap(CaptionTimeline.projected(project: p).first)
        XCTAssertEqual(cue.startTicks, 600)
        XCTAssertEqual(cue.durationTicks, 300)
        let analysis = BeatAnalysis(markers: [.init(time: 0.5, strength: 1)], estimatedBPM: 120)
        let guide = try XCTUnwrap(BeatGuide(analysis: analysis, sourceClip: p.clips[0]))
        XCTAssertEqual(guide.timelineTicks, [450])
        XCTAssertEqual(guide.estimatedBPM, 240)
    }

    func testV7RejectsOlderVersionAndRetainsOtherFeatures() throws {
        var (p, shot, _, _) = fixture()
        try p.setMotion(clipID: shot.id, preset: .pullOut)
        try p.setPlaybackSpeed(clipID: shot.id, speed: .double)
        let bytes = try JSONEncoder().encode(p)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(object["version"] as? Int, 7)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: bytes), p)
        for version in 1...6 {
            object["version"] = version
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: object)))
        }
        try p.setPlaybackSpeed(clipID: shot.id, speed: nil)
        let restored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
        XCTAssertEqual(restored["version"] as? Int, 4)
    }

    func testUnalignedAndUnsupportedRatesAreAtomic() throws {
        var (p, shot, _, _) = fixture()
        try p.trim(clipID: shot.id, sourceStartTicks: 0, sourceDurationTicks: 1199)
        let odd = p
        XCTAssertThrowsError(try p.setPlaybackSpeed(clipID: shot.id, speed: .double))
        XCTAssertEqual(p, odd)
        try p.reverse(clipID: shot.id)
        let reversed = p
        XCTAssertThrowsError(try p.setPlaybackSpeed(clipID: shot.id, speed: .half))
        XCTAssertEqual(p, reversed)
        XCTAssertNil(PlaybackSpeed.quarter.duration(forSourceTicks: Int64.max))
        XCTAssertNil(PlaybackSpeed.quadruple.duration(forSourceTicks: 3))
    }
}
