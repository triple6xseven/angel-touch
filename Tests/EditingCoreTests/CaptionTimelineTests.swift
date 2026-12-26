// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class CaptionTimelineTests: XCTestCase {
    func testWordsGroupFromRelativeTimingToAbsoluteSourceAndClipEnd() throws {
        let words = [CaptionWord(timestamp: 0.1, duration: 0.2, text: "  Hello  "),
                     .init(timestamp: 0.4, duration: 0.3, text: "world"),
                     .init(timestamp: 0.7, duration: 0.1, text: "!"),
                     .init(timestamp: 1.65, duration: 0.5, text: "Last"),
                     .init(timestamp: 2, duration: 0.1, text: "outside"),
                     .init(timestamp: -0.5, duration: 1, text: "invalid"),
                     .init(timestamp: .nan, duration: 0.3, text: "invalid"),
                     .init(timestamp: 1, duration: .infinity, text: "invalid"),
                     .init(timestamp: 1, duration: 0.1, text: "\n\t")]
        let cues = CaptionTimeline.cues(words: words, sourceStartTicks: 6000, sourceDurationTicks: 1200)
        XCTAssertEqual(cues.map(\.startTicks), [6060, 6990])
        XCTAssertEqual(cues.map(\.durationTicks), [420, 210])
        XCTAssertEqual(cues.map(\.text), ["Hello world!", "Last"])
        let again = CaptionTimeline.cues(words: words, sourceStartTicks: 6000, sourceDurationTicks: 1200)
        XCTAssertEqual(again.map(\.text), cues.map(\.text))
        XCTAssertEqual(again.map(\.startTicks), cues.map(\.startTicks))
        XCTAssertEqual(again.map(\.durationTicks), cues.map(\.durationTicks))
        // IDs remain independent across assets that happen to record the same text.
        XCTAssertTrue(Set(cues.map(\.id)).isDisjoint(with: Set(again.map(\.id))))
    }

    func testGroupingWrapsAndPreservesLongAndOverlappingWords() throws {
        let a = String(repeating: "a", count: 40)
        let b = String(repeating: "b", count: 40)
        let c = String(repeating: "c", count: 40)
        let words = [CaptionWord(timestamp: 0, duration: 1, text: a),
                     .init(timestamp: 0.5, duration: 1, text: b),
                     .init(timestamp: 1, duration: 1, text: c)]
        let cues = CaptionTimeline.cues(words: words, sourceStartTicks: 0, sourceDurationTicks: 1200)
        XCTAssertEqual(cues.map(\.startTicks), [0, 600, 900])
        XCTAssertEqual(cues.map(\.durationTicks), [600, 300, 300])
        XCTAssertEqual(cues.map(\.text), [a + "\n" + b, a + "\n" + b + "\n" + c, c])
        let long = CaptionTimeline.cues(words: [.init(timestamp: 0, duration: 7, text: "Sustained")],
                                        sourceStartTicks: 60, sourceDurationTicks: 4_200)
        XCTAssertEqual(long.map(\.startTicks), [60, 1860, 3660])
        XCTAssertEqual(long.map(\.durationTicks), [1800, 1800, 600])
        XCTAssertTrue(long.allSatisfy { $0.text == "Sustained" })
    }

    func testInvalidRangesAndOverflowDoNotTrap() {
        let words = [CaptionWord(timestamp: 0, duration: 1, text: "Okay")]
        XCTAssertTrue(CaptionTimeline.cues(words: words, sourceStartTicks: -1, sourceDurationTicks: 600).isEmpty)
        XCTAssertTrue(CaptionTimeline.cues(words: words, sourceStartTicks: .max, sourceDurationTicks: 1).isEmpty)
        XCTAssertTrue(CaptionTimeline.cues(words: words, sourceStartTicks: 0, sourceDurationTicks: 0).isEmpty)
        XCTAssertTrue(CaptionTimeline.cues(words: [.init(timestamp: Double.greatestFiniteMagnitude,
                                                        duration: 1, text: "Invalid")],
                                          sourceStartTicks: 0, sourceDurationTicks: .max).isEmpty)
        let enormous = CaptionTimeline.cues(words: [.init(timestamp: 0, duration: 30_000, text: "Long")],
                                            sourceStartTicks: 0, sourceDurationTicks: 18_000_000)
        XCTAssertTrue(enormous.isEmpty) // exceeds the model limit, never partially returned
    }

    func testProjectProjectionIntersectsSplitTrimAndDuplicateInsteadOfCopyingSourceCaptions() throws {
        let asset = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 2400,
            captionCues: [.init(startTicks: 300, durationTicks: 900, text: "First"),
                          .init(startTicks: 1500, durationTicks: 300, text: "Second")])
        let clip = Clip(assetID: asset.id, sourceStartTicks: 600, sourceDurationTicks: 1200, timelineStartTicks: 1200)
        var project = Project(assets: [asset], clips: [clip])
        XCTAssertEqual(try CaptionTimeline.projected(project: project), [
            .init(startTicks: 1200, durationTicks: 600, text: "First"),
            .init(startTicks: 2100, durationTicks: 300, text: "Second")])
        let tail = try project.split(clipID: clip.id, atTimelineTick: 1500)
        _ = try project.duplicate(clipID: tail)
        let split = try CaptionTimeline.projected(project: project)
        XCTAssertEqual(split.map(\.startTicks), [1200, 1500, 2100, 2400, 3000])
        XCTAssertEqual(split.map(\.durationTicks), [300, 300, 300, 300, 300])
        XCTAssertEqual(split.map(\.text), ["First", "First", "Second", "First", "Second"])
        try project.trim(clipID: tail, sourceStartTicks: 1200, sourceDurationTicks: 600)
        let trimmed = try CaptionTimeline.projected(project: project)
        XCTAssertEqual(trimmed.map(\.startTicks), [1200, 2100, 2400, 3000])
        XCTAssertEqual(trimmed.map(\.text), ["First", "Second", "First", "Second"])
        XCTAssertEqual(project.assets[0].captionCues, asset.captionCues)
    }

    func testReversedCaptionThrowsRatherThanSilentlyDropping() throws {
        let asset = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 1800,
                               captionCues: [.init(startTicks: 300, durationTicks: 600, text: "Words")])
        let reversed = Clip(assetID: asset.id, sourceDurationTicks: 1200, reversed: true)
        XCTAssertThrowsError(try CaptionTimeline.projected(project: .init(assets: [asset], clips: [reversed]))) {
            XCTAssertEqual($0 as? CaptionTimelineError, .reversedCaption)
        }
        let outside = Clip(assetID: asset.id, sourceStartTicks: 900, sourceDurationTicks: 900, reversed: true)
        XCTAssertTrue(try CaptionTimeline.projected(project: .init(assets: [asset], clips: [outside])).isEmpty)
    }

    func testActiveAndSRTCombineMultipleTracksWithExclusiveEnds() throws {
        let a = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600,
                           captionCues: [.init(startTicks: 0, durationTicks: 600, text: "A\nsecond line")])
        let b = MediaAsset(filename: "b.wav", kind: .audio, durationTicks: 600,
                           captionCues: [.init(startTicks: 0, durationTicks: 600, text: "Б")])
        let project = Project(assets: [a, b], clips: [
            .init(assetID: b.id, sourceDurationTicks: 600, timelineStartTicks: 300, track: 1),
            .init(assetID: a.id, sourceDurationTicks: 600, track: 0)])
        let projected = try CaptionTimeline.projected(project: project)
        XCTAssertEqual(CaptionTimeline.activeText(at: -1, cues: projected), "")
        XCTAssertEqual(CaptionTimeline.activeText(at: 0, cues: projected), "A\nsecond line")
        XCTAssertEqual(CaptionTimeline.activeText(at: 300, cues: projected), "A\nsecond line\nБ")
        XCTAssertEqual(CaptionTimeline.activeText(at: 600, cues: projected), "Б")
        XCTAssertEqual(CaptionTimeline.activeText(at: 900, cues: projected), "")
        let srt = try CaptionTimeline.srt(project: project)
        XCTAssertEqual(srt, "1\n00:00:00,000 --> 00:00:00,500\nA\nsecond line\n\n" +
                       "2\n00:00:00,500 --> 00:00:01,000\nA\nsecond line\nБ\n\n" +
                       "3\n00:00:01,000 --> 00:00:01,500\nБ\n\n")
    }

    func testSRTInjectionAndMillisecondBoundaries() throws {
        let text = "Hey!\n\n9\r\n00:00:01,000 --> 00:00:02,000\n<i>safe</i>"
        let asset = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 2,
            captionCues: [.init(startTicks: 0, durationTicks: 1, text: text),
                          .init(startTicks: 1, durationTicks: 1, text: "next")])
        let project = Project(assets: [asset], clips: [.init(assetID: asset.id, sourceDurationTicks: 2)])
        let srt = try CaptionTimeline.srt(project: project)
        XCTAssertTrue(srt.contains("00:00:00,000 --> 00:00:00,001"))
        XCTAssertTrue(srt.contains("00:00:00,001 --> 00:00:00,003"))
        XCTAssertTrue(srt.contains("Hey!\n9\n00:00:01,000 → 00:00:02,000\n&lt;i&gt;safe&lt;/i&gt;"))
        XCTAssertEqual(srt.components(separatedBy: " --> ").count, 3) // only the two actual timing records
        XCTAssertFalse(srt.contains("Hey!\n\n9"))
    }

    func testVeryLargeTimelineProjectsSafelyAndSRTReportsItsLimit() throws {
        let asset = MediaAsset(filename: "a.mov", kind: .video, durationTicks: 600,
                               captionCues: [.init(startTicks: 0, durationTicks: 600, text: "End")])
        let huge = Project(assets: [asset], clips: [.init(assetID: asset.id, sourceDurationTicks: 600,
                                                        timelineStartTicks: Int64.max - 600)])
        let projected = try CaptionTimeline.projected(project: huge)
        XCTAssertEqual(projected.first?.startTicks, Int64.max - 600)
        XCTAssertEqual(CaptionTimeline.activeText(at: Int64.max - 1, cues: projected), "End")
        XCTAssertEqual(CaptionTimeline.activeText(at: Int64.max, cues: projected), "")
        XCTAssertThrowsError(try CaptionTimeline.srt(project: huge)) {
            XCTAssertEqual($0 as? CaptionTimelineError, .srtTimeLimit)
        }
    }
}
