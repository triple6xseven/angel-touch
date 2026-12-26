// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class CaptionBurnPlanTests: XCTestCase {
    private func cue(_ start: Int64, _ end: Int64, _ text: String) -> CaptionCue {
        CaptionCue(startTicks: start, durationTicks: end - start, text: text)
    }

    private func movie(_ cues: [CaptionCue]?, duration: Int64 = 120) -> Project {
        let asset = MediaAsset(filename: "video.mov", kind: .video, durationTicks: duration,
                               captionCues: cues)
        return Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: duration)])
    }

    private func plan(_ project: Project, style: CaptionBurnStyle = .classic) throws -> CaptionBurnPlan {
        // Evaluate the throwing operation before XCTUnwrap so expected errors
        // reach XCTAssertThrowsError without registering an assertion failure.
        let result = try CaptionBurnPlan.make(project: project, style: style)
        return try XCTUnwrap(result)
    }

    private func interval(_ start: Int64, _ end: Int64, _ text: String) -> CaptionBurnInterval {
        CaptionBurnInterval(startTicks: start, endTicks: end, text: text)
    }

    private func active(_ plan: CaptionBurnPlan, at tick: Int64) -> String {
        plan.intervals.first(where: { $0.startTicks <= tick && tick < $0.endTicks })?.text ?? ""
    }

    func testBurnInCanvasBoundaryPreservesOriginalSRTAndRejectsOversize() throws {
        var p = movie([cue(0, 60, "A")])
        let original = try CaptionTimeline.srt(project: p)
        for (width, height) in [(1920,1080),(3840,2160),(2160,3840),(4096,2024)] {
            p.canvasWidth = width; p.canvasHeight = height
            XCTAssertNotNil(try CaptionBurnPlan.make(project: p, style: .classic))
        }
        for (width, height) in [(4096,2048),(4096,2160),(4032,3024),(5000,1000),(7680,4320),(1921,1080)] {
            p.canvasWidth = width; p.canvasHeight = height
            XCTAssertThrowsError(try CaptionBurnPlan.make(project: p, style: .classic)) {
                XCTAssertEqual($0 as? CaptionBurnPlanError, .canvasLimit)
            }
            XCTAssertEqual(try CaptionTimeline.srt(project: p), original)
        }
    }

    func testNilOnlyWhenNoProjectedCaptionsIncludingUnselectedSourceAndHugeEmptyMovie() throws {
        XCTAssertNil(try CaptionBurnPlan.make(project: .init(), style: .classic))
        XCTAssertNil(try CaptionBurnPlan.make(project: movie(nil), style: .bold))
        XCTAssertNil(try CaptionBurnPlan.make(project: movie([]), style: .minimal))
        XCTAssertNil(try CaptionBurnPlan.make(project: movie(nil, duration: Int64.max), style: .classic))
        var p = movie([cue(0, 40, "outside")], duration: 100)
        p.clips[0].sourceStartTicks = 40
        p.clips[0].sourceDurationTicks = 60
        p.clips[0].reversed = true
        XCTAssertNil(try CaptionBurnPlan.make(project: p, style: .classic))
    }

    func testTrimmedDuplicatedSourceProjectsExactOffsetsAndKeepsAssetsUnchanged() throws {
        let asset = MediaAsset(filename: "source.mov", kind: .video, durationTicks: 350,
            captionCues: [cue(50, 150, "Left"), cue(190, 250, "Right")])
        let clip = Clip(assetID: asset.id, sourceStartTicks: 100, sourceDurationTicks: 200,
                        timelineStartTicks: 300)
        var p = Project(assets: [asset], clips: [clip])
        _ = try p.duplicate(clipID: clip.id)
        let before = p
        let made = try plan(p)
        XCTAssertEqual(made.durationTicks, 700)
        XCTAssertEqual(made.intervals, [
            interval(300, 360, "Left"), interval(400, 460, "Right"),
            interval(500, 560, "Left"), interval(600, 660, "Right")
        ])
        XCTAssertEqual(p, before)
        XCTAssertEqual(p.assets, [asset])
    }

    func testOverlapUsesPlainCanonicalTrackOrderingWhileSRTStaysEscapedAndExact() throws {
        let text = "  A & <i>plain</i> -->  "
        let a = MediaAsset(filename: "video.mov", kind: .video, durationTicks: 101,
                           captionCues: [cue(1, 65, text)])
        let b = MediaAsset(filename: "audio.wav", kind: .audio, durationTicks: 101,
                           captionCues: [cue(21, 60, "B")])
        let p = Project(assets: [a, b], clips: [
            Clip(assetID: a.id, sourceDurationTicks: 101, track: 2),
            Clip(assetID: b.id, sourceDurationTicks: 101, track: 0)])
        let literal = "A & <i>plain</i> -->"
        let expected = [interval(20, 40, literal), interval(40, 60, "B\n" + literal),
                        interval(60, 80, literal)]
        let srt = try CaptionTimeline.srt(project: p)
        let escaped = "A &amp; &lt;i&gt;plain&lt;/i&gt; →"
        XCTAssertEqual(srt, "1\n00:00:00,001 --> 00:00:00,035\n" + escaped + "\n\n"
             + "2\n00:00:00,035 --> 00:00:00,100\nB\n" + escaped + "\n\n"
             + "3\n00:00:00,100 --> 00:00:00,108\n" + escaped + "\n\n")
        let projected = try CaptionTimeline.projected(project: p)
        for style in CaptionBurnStyle.allCases {
            let made = try plan(p, style: style)
            XCTAssertEqual(made.style, style)
            XCTAssertEqual(made.durationTicks, 101)
            XCTAssertEqual(made.intervals, expected)
            for f in stride(from: Int64.zero, to: made.durationTicks, by: 20) {
                XCTAssertEqual(active(made, at: f), CaptionTimeline.activeText(at: f, cues: projected))
            }
        }
        XCTAssertEqual(try CaptionTimeline.srt(project: p), srt)
    }

    func testCeilingSharedBoundariesPreservesFrameAssignmentAndPartialFinalEndpoint() throws {
        let p = movie([cue(0, 21, "A"), cue(25, 61, "B"), cue(61, 101, "C")], duration: 101)
        let made = try plan(p)
        XCTAssertEqual(CaptionBurnPlan.frameTicks, 20)
        XCTAssertEqual(made.durationTicks, 101)
        // The small gap [21,25) contains no frame. Every sampled frame still
        // has exactly the text assigned by the original half-open intervals.
        XCTAssertEqual(made.intervals, [
            interval(0, 40, "A"), interval(40, 80, "B"), interval(80, 101, "C")
        ])
        XCTAssertEqual(active(made, at: 20), "A")
        XCTAssertEqual(active(made, at: 40), "B")
        XCTAssertEqual(active(made, at: 60), "B")
        XCTAssertEqual(active(made, at: 80), "C")
        XCTAssertEqual(active(made, at: 100), "C")
        XCTAssertEqual(active(made, at: 101), "")
    }

    func testDurationUsesEntireMontageIncludingLaterUncaptionedMedia() throws {
        var p = movie([cue(0, 41, "early")], duration: 41)
        let audio = MediaAsset(filename: "bed.wav", kind: .audio, durationTicks: 100)
        p.assets.append(audio)
        p.clips.append(Clip(assetID: audio.id, sourceDurationTicks: 100,
                            timelineStartTicks: 120, track: 1))
        let made = try plan(p)
        XCTAssertEqual(made.durationTicks, 220)
        XCTAssertEqual(made.intervals, [interval(0, 60, "early")])
        XCTAssertEqual(active(made, at: 40), "early")
        XCTAssertEqual(active(made, at: 60), "")
    }

    func testTinyIntervalsOnAFrameAreRepresentableButBetweenFramesFailClosed() throws {
        XCTAssertEqual(try plan(movie([cue(0, 1, "tiny")], duration: 1)).intervals,
                       [interval(0, 1, "tiny")])
        XCTAssertEqual(try plan(movie([cue(20, 21, "last frame")], duration: 21)).intervals,
                       [interval(20, 21, "last frame")])
        XCTAssertEqual(try plan(movie([cue(0, 1, "same"), cue(1, 2, "same")], duration: 2)).intervals,
                       [interval(0, 2, "same")])
        for (start, end) in [(Int64(1), Int64(20)), (19, 20), (21, 22)] {
            XCTAssertThrowsError(try plan(movie([cue(start, end, "unsampled")], duration: 40))) {
                XCTAssertEqual($0 as? CaptionBurnPlanError, .unrepresentableInterval)
            }
        }

        // Both individual captions could be long enough, yet a combined
        // text change at a cross-track boundary still needs a sampled frame.
        var p = movie([cue(0, 101, "A")], duration: 101)
        let b = MediaAsset(filename: "b.wav", kind: .audio, durationTicks: 101,
                           captionCues: [cue(1, 2, "B")])
        p.assets.append(b)
        p.clips.append(Clip(assetID: b.id, sourceDurationTicks: 101, track: 1))
        XCTAssertThrowsError(try plan(p)) { XCTAssertEqual($0 as? CaptionBurnPlanError, .unrepresentableInterval) }
    }

    func testInvalidReversedAndUncleanProjectsDoNotReturnPartialPlans() throws {
        var p = movie([cue(0, 40, "caption")])
        p.clips[0].reversed = true
        XCTAssertThrowsError(try CaptionBurnPlan.make(project: p, style: .classic)) {
            XCTAssertEqual($0 as? CaptionTimelineError, .reversedCaption)
        }
        p.clips[0].reversed = false
        p.canvasWidth = 0
        XCTAssertThrowsError(try CaptionBurnPlan.make(project: p, style: .classic)) {
            XCTAssertEqual($0 as? TimelineError, .invalidCanvas)
        }
        XCTAssertThrowsError(try plan(movie([cue(0, 40, "\u{1}")]))) {
            XCTAssertEqual($0 as? CaptionTimelineError, .invalidCaptionText)
        }
        for error in [CaptionBurnPlanError.durationLimit, .complexityLimit, .invalidRange, .unrepresentableInterval] {
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true)
        }
    }

    func testDurationAndCombinedLayerCountLimits() throws {
        let maximum = CaptionBurnPlan.maximumDurationTicks
        XCTAssertEqual(try plan(movie([cue(0, 20, "start")], duration: maximum)).durationTicks, maximum)
        for duration in [maximum + 1, Int64.max] {
            XCTAssertThrowsError(try plan(movie([cue(0, 20, "start")], duration: duration))) {
                XCTAssertEqual($0 as? CaptionBurnPlanError, .durationLimit)
            }
        }
        let count = CaptionBurnPlan.maximumIntervals
        let distinct = (0...count).map { cue(Int64($0) * 20, Int64($0 + 1) * 20, "caption \($0)") }
        XCTAssertEqual(try plan(movie(Array(distinct.prefix(count)), duration: Int64(count) * 20)).intervals.count,
                       count)
        XCTAssertThrowsError(try plan(movie(distinct, duration: Int64(count + 1) * 20))) {
            XCTAssertEqual($0 as? CaptionBurnPlanError, .complexityLimit)
        }
    }

    func testProjectedCueLimitBoundsWorkEvenBeforeIdenticalLayersMerge() throws {
        let count = CaptionBurnPlan.maximumProjectedCues
        let repeated = (0..<count).map { cue(Int64($0), Int64($0 + 1), "same") }
        var p = movie(repeated, duration: Int64(count))
        XCTAssertEqual(try plan(p).intervals, [interval(0, Int64(count), "same")])
        _ = try p.duplicate(clipID: p.clips[0].id)
        XCTAssertThrowsError(try plan(p)) {
            XCTAssertEqual($0 as? CaptionBurnPlanError, .complexityLimit)
        }
    }

    func testPerLayerAndAggregateUTF8LimitsIncludingCombinedSeparator() throws {
        let size = CaptionCue.maximumTextUTF8Bytes
        var p = movie([cue(0, 40, String(repeating: "a", count: size - 1))], duration: 40)
        let other = MediaAsset(filename: "b.wav", kind: .audio, durationTicks: 40,
                               captionCues: [cue(0, 40, String(repeating: "b", count: size))])
        p.assets.append(other)
        p.clips.append(Clip(assetID: other.id, sourceDurationTicks: 40, track: 1))
        XCTAssertEqual(try plan(p).intervals[0].text.utf8.count, CaptionBurnPlan.maximumTextUTF8Bytes)
        p.assets[0].captionCues?[0].text = String(repeating: "a", count: size)
        XCTAssertThrowsError(try plan(p)) {
            XCTAssertEqual($0 as? CaptionBurnPlanError, .complexityLimit)
        }

        let limit = CaptionBurnPlan.maximumTotalTextUTF8Bytes / size
        let cues = (0...limit).map { i in
            let suffix = String(i)
            return cue(Int64(i) * 20, Int64(i + 1) * 20,
                       String(repeating: "x", count: size - suffix.utf8.count) + suffix)
        }
        let exact = try plan(movie(Array(cues.prefix(limit)), duration: Int64(limit) * 20))
        XCTAssertEqual(exact.intervals.reduce(0) { $0 + $1.text.utf8.count },
                       CaptionBurnPlan.maximumTotalTextUTF8Bytes)
        XCTAssertThrowsError(try plan(movie(cues, duration: Int64(limit + 1) * 20))) {
            XCTAssertEqual($0 as? CaptionBurnPlanError, .complexityLimit)
        }
    }

    func testEverySampledFrameAgreesWithIndependentExactTimeOracleAcrossSubframeChanges() throws {
        let boundaries: [Int64] = [0, 1, 19, 20, 21, 39, 40, 41, 60, 61]
        let ranges = boundaries.flatMap { start in boundaries.filter { $0 > start }.map { (start, $0) } }
        for (aStart, aEnd) in ranges {
            for (bStart, bEnd) in ranges {
                var p = movie([cue(aStart, aEnd, "A")], duration: 61)
                let other = MediaAsset(filename: "b.wav", kind: .audio, durationTicks: 61,
                                       captionCues: [cue(bStart, bEnd, "B")])
                p.assets.append(other)
                p.clips.append(Clip(assetID: other.id, sourceDurationTicks: 61, track: 1))

                // Direct per-tick oracle without using the production projection
                // or sweep. Find every nonempty run of a distinct visual state.
                var expected: [String] = []
                for tick in Int64(0)..<61 {
                    let a = aStart <= tick && tick < aEnd
                    let b = bStart <= tick && tick < bEnd
                    expected.append(a && b ? "A\nB" : a ? "A" : b ? "B" : "")
                }
                var unrepresentable = false, i = 0
                while i < expected.count {
                    var j = i + 1
                    while j < expected.count, expected[j] == expected[i] { j += 1 }
                    if !expected[i].isEmpty && !(i..<j).contains(where: { $0.isMultiple(of: 20) }) {
                        unrepresentable = true
                        break
                    }
                    i = j
                }
                if unrepresentable {
                    XCTAssertThrowsError(try plan(p)) {
                        XCTAssertEqual($0 as? CaptionBurnPlanError, .unrepresentableInterval)
                    }
                } else {
                    let made = try plan(p)
                    for f in stride(from: Int64(0), to: 61, by: 20) {
                        XCTAssertEqual(active(made, at: f), expected[Int(f)])
                    }
                    XCTAssertTrue(zip(made.intervals, made.intervals.dropFirst()).allSatisfy { pair in
                        pair.0.endTicks <= pair.1.startTicks
                    })
                }
            }
        }
    }
}
