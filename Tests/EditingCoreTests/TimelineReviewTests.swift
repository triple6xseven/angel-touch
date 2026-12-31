// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TimelineReviewTests: XCTestCase {
    private let movie = MediaAsset(filename: "Private-file.mov", kind: .video, durationTicks: 10_000)
    private let photo = MediaAsset(filename: "Still.png", kind: .image, durationTicks: 10_000)
    private let audio = MediaAsset(filename: "Room.wav", kind: .audio, durationTicks: 10_000)

    private func scan(_ clips: [Clip], extra: [MediaAsset] = [], steps: Int = 2) throws -> TimelineReview {
        let project = Project(assets: [movie, photo, audio] + extra, clips: clips)
        return try TimelineReview(index: TimelinePresentationIndex(project), shortSteps: steps)
    }

    private func clip(_ source: MediaAsset, at tick: Int64, length: Int64, from start: Int64 = 0,
                      track: Int = 0, speed: PlaybackSpeed? = nil, reversed: Bool = false) -> Clip {
        Clip(assetID: source.id, sourceStartTicks: start, sourceDurationTicks: length, timelineStartTicks: tick,
             track: track, reversed: reversed, playbackSpeed: speed)
    }

    func testVisualCoverageUsesEveryTrackAndReportsLeadingMiddleAndTrailingHoles() throws {
        let shots = [clip(movie, at: 20, length: 60), clip(movie, at: 100, length: 120, from: 60),
                     clip(photo, at: 40, length: 55, track: 1), clip(photo, at: 220, length: 10, track: 1),
                     clip(audio, at: 0, length: 300, track: 2)]
        let result = try scan(shots.reversed())
        XCTAssertEqual(result.gaps.map(\.primary.span), [0..<20, 95..<100, 230..<300])
        XCTAssertEqual(result.uncoveredTicks, 95)
        XCTAssertEqual(result.shortShots.map(\.primary.span), [220..<230])
        XCTAssertTrue(result.repeats.isEmpty)
        XCTAssertEqual(result, try scan(shots))
    }

    func testAudioTracksDoNotProveAPictureAndRepeatedStillsAreExcluded() throws {
        let audioOnly = try scan([clip(audio, at: 0, length: 200)])
        XCTAssertEqual(audioOnly.gaps.map(\.primary.span), [0..<200])
        XCTAssertTrue(audioOnly.shortShots.isEmpty)
        XCTAssertEqual(try scan([]).uncoveredTicks, 0)
        let result = try scan([clip(photo, at: 0, length: 20), clip(photo, at: 20, length: 20),
                               clip(audio, at: 0, length: 20, track: 1), clip(audio, at: 20, length: 20, track: 1)])
        XCTAssertTrue(result.gaps.isEmpty)
        XCTAssertTrue(result.repeats.isEmpty)
        XCTAssertEqual(result.shortShots.count, 2)
    }

    func testShortShotUsesTimelineDurationAndGridIsHalfOpen() throws {
        let fast = clip(movie, at: 1, length: 80, speed: .quadruple)
        let slow = clip(movie, at: 21, length: 20, from: 80, speed: .quarter)
        let flash = clip(photo, at: 101, length: 19)
        let result = try scan([slow, fast, flash], steps: 1)
        XCTAssertEqual(result.shortShots.map(\.primary.clipID), [fast.id, flash.id])
        XCTAssertEqual(result.shortShots.map(\.primary.gridPositions), [1, 0])
        XCTAssertEqual(result.gaps.first?.primary.gridPositions, 1)
        XCTAssertThrowsError(try scan([fast], steps: 0))
        XCTAssertThrowsError(try scan([fast], steps: .max))
        XCTAssertThrowsError(try scan([clip(movie, at: 0, length: 100, from: 9_970)]))
    }

    func testReusedSourceSpanHasTwoIndependentPlaybackAddresses() throws {
        let first = clip(movie, at: 600, length: 300, from: 100)
        let second = clip(movie, at: 0, length: 240, from: 300, speed: .double)
        let otherFile = MediaAsset(filename: movie.filename, kind: .video, durationTicks: 10_000)
        let third = clip(otherFile, at: 1_000, length: 400, from: 100)
        let adjacent = clip(movie, at: 1_400, length: 120, from: 540)
        let review = try scan([second, third, first, adjacent], extra: [otherFile])
        XCTAssertEqual(review.repeats.count, 1)
        let hit = try XCTUnwrap(review.repeats.first)
        XCTAssertEqual(hit.sharedSource, 300..<400)
        XCTAssertEqual(hit.primary.clipID, first.id)
        XCTAssertEqual(hit.primary.span, 800..<900)
        XCTAssertEqual(hit.other?.clipID, second.id)
        XCTAssertEqual(hit.other?.span, 0..<50)
        XCTAssertEqual(hit.primary.track, 0)
    }

    func testSkippedSamplesNeverManufactureASeekIntoTheSharedSource() throws {
        let fast = clip(movie, at: 0, length: 4, speed: .quadruple)
        let trimmed = clip(movie, at: 40, length: 3, from: 1)
        let report = try scan([fast, trimmed])
        let repeated = try XCTUnwrap(report.repeats.first)
        XCTAssertEqual(repeated.sharedSource, 1..<4)
        XCTAssertTrue(repeated.primary.hasSourceSamples)
        let comparison = try XCTUnwrap(repeated.other)
        XCTAssertFalse(comparison.hasSourceSamples)
        XCTAssertEqual(comparison.span, 0..<1)
        // The only possible fallback is the entire clip, explicitly marked as such.
        XCTAssertNil(TimelineReview.sampledTicks(in: 1..<4, map: try XCTUnwrap(fast.timeMap)))
        let earlier = clip(movie, at: 0, length: 600, speed: .double)
        let later = clip(movie, at: 600, length: 600, from: 1, speed: .double)
        let each = try XCTUnwrap(scan([earlier, later]).repeats.first)
        XCTAssertEqual(each.primary.span, 600..<900)
        XCTAssertEqual(each.other?.span, 1..<300)
        XCTAssertEqual(each.sharedSource, 1..<600)
    }

    func testReverseAndNonlinearProjectionsAgreeWithEnumeratedSamples() throws {
        for reverse in [true, false] {
            let map = try XCTUnwrap(ClipTimeMap(sourceStart: 10, sourceDuration: 21, timelineStart: 5,
                                                timelineDuration: 17, reversed: reverse, knots: [
                .init(timelineOffset: 0, sourceOffset: 0), .init(timelineOffset: 4, sourceOffset: 14),
                .init(timelineOffset: 17, sourceOffset: 21)
            ]))
            for a: Int64 in 8...33 {
                for b in a...34 {
                    let covered = (5..<22).map(Int64.init).filter {
                        map.sourceSample(atTimelineTick: $0).map((a..<b).contains) == true
                    }
                    let expected = covered.first.flatMap { first in covered.last.map { first..<($0+1) } }
                    XCTAssertEqual(TimelineReview.sampledTicks(in: a..<b, map: map), expected)
                }
            }
        }
        let a = clip(movie, at: 0, length: 120, from: 200, reversed: true)
        let b = clip(movie, at: 200, length: 100, from: 170)
        let item = try XCTUnwrap(scan([b, a]).repeats.first)
        XCTAssertEqual(item.other?.span, 50..<120)
        XCTAssertEqual(item.primary.span, 230..<300)
    }

    func testSweepUsesOnlyVerifiedPairsEvenForChainsEqualNamesAndNesting() throws {
        let shots = [clip(movie, at: 0, length: 100), clip(movie, at: 200, length: 100, from: 80),
                     clip(movie, at: 400, length: 100, from: 160)]
        let chain = try scan(shots)
        XCTAssertEqual(chain.repeats.compactMap(\.sharedSource), [80..<100, 160..<180])
        let first = clip(movie, at: 0, length: 50, from: 100)
        let second = clip(movie, at: 50, length: 100, from: 500)
        let long = clip(movie, at: 1_000, length: 1_000)
        let nested = try scan([first, second, long])
        XCTAssertEqual(nested.repeats.map(\.primary.clipID), [long.id, long.id])
        XCTAssertEqual(Set(nested.repeats.map(\.id)).count, 2)
        XCTAssertEqual(nested, try scan([long, second, first]))
        let overlay = clip(movie, at: 0, length: 50, from: 100, track: 1)
        XCTAssertEqual(try scan([overlay, first]), try scan([first, overlay]))
        XCTAssertEqual(try scan([overlay, first]).repeats.first?.primary.track, 1)
    }

    func testScopeIncludesWholePairAndCanMarkEitherSideWithoutLeakingOtherState() throws {
        let clips = [clip(movie, at: 0, length: 100), clip(movie, at: 200, length: 100, from: 40)]
        let review = try scan(clips)
        let gap = try XCTUnwrap(review.gaps.first)
        let match = try XCTUnwrap(review.repeats.first)
        let first = try XCTUnwrap(match.other)
        let scope = try XCTUnwrap(TimelineRange(startTick: 40, endTick: 101))
        XCTAssertEqual(review.findings(.noPicture, touching: scope), [gap])
        XCTAssertEqual(review.findings(.repeatedVideo, touching: scope), [match])
        XCTAssertEqual(first.span, 40..<100)
        XCTAssertEqual(match.primary.span, 200..<260)
        var session = TimelineEditSession()
        session.reconcile(with: Project(assets: [movie], clips: clips))
        session.toggle(clips[0].id)
        try session.addMarker(at: 0, color: .gold, note: "Keep")
        try gap.primary.mark(in: &session)
        XCTAssertEqual(session.range, TimelineRange(startTick: 100, endTick: 200))
        XCTAssertEqual(review.findings(.repeatedVideo, touching: session.range), [])
        try first.mark(in: &session)
        XCTAssertEqual(session.range, TimelineRange(startTick: 40, endTick: 100))
        let tooLong = try XCTUnwrap(scan([clip(movie, at: 900, length: 50)]).gaps.first)
        XCTAssertThrowsError(try tooLong.primary.mark(in: &session))
        XCTAssertEqual(session.range, TimelineRange(startTick: 40, endTick: 100))
        XCTAssertEqual(session.selectedIDs, [clips[0].id])
        XCTAssertEqual(session.markers.first?.note, "Keep")
    }

    func testCSVHasExactExclusiveBoundsAndNoSourceNamesEvenIfLocalNameLooksLikeAFormula() throws {
        let local = MediaAsset(filename: "=SUM(1,2).mov", kind: .video, durationTicks: 1_000)
        let clip1 = clip(local, at: 1, length: 40), clip2 = clip(local, at: 80, length: 20)
        let review = try scan([clip1, clip2], extra: [local])
        let text = String(decoding: try review.csv(), as: UTF8.self)
        XCTAssertFalse(text.contains("SUM"))
        XCTAssertFalse(text.contains(local.id.uuidString))
        XCTAssertFalse(text.contains(clip1.id.uuidString))
        XCTAssertTrue(text.contains("noPicture,,0,1,00:00:00:00,00:00:00:00,1,interval"))
        XCTAssertTrue(text.contains("repeatedVideo,0,80,100,00:00:00:04,00:00:00:05,1,interval,0,1,21,interval,0,20"))
        let rows = text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertEqual(rows.count, 6)
        for row in rows { XCTAssertEqual(row.components(separatedBy: ",").count, 14) }
        let work = try XCTUnwrap(TimelineRange(startTick: 41, endTick: 80))
        let subset = String(decoding: try review.csv(touching: work), as: UTF8.self)
        XCTAssertTrue(subset.contains("noPicture,,41,80,"))
        XCTAssertFalse(subset.contains("shortShot"))
        XCTAssertFalse(subset.contains("repeatedVideo"))
    }

    func testEightThousandReusesHaveLinearResultsAndStableOrdering() throws {
        let clips = (0..<8_192).map { clip(movie, at: Int64($0) * 20, length: 20) }
        let result = try scan(clips)
        XCTAssertEqual(result.repeats.count, 8_191)
        XCTAssertEqual(result.shortShots.count, 8_192)
        XCTAssertTrue(result.gaps.isEmpty)
        XCTAssertEqual(result.repeats.last?.primary.span.lowerBound, 8_191 * 20)
        XCTAssertTrue(result.repeats.allSatisfy { $0.other?.clipID == clips[0].id })
        XCTAssertEqual(Set(result.repeats.map(\.id)).count, 8_191)
        XCTAssertLessThan(try result.csv().count, TimelineReview.maximumReportBytes)
    }

    func testExtremeEndCannotOverflowTheGridOrTheSampleSearch() throws {
        let nearEnd = clip(movie, at: .max - 20, length: 20)
        let review = try scan([nearEnd])
        XCTAssertEqual(review.uncoveredTicks, .max - 20)
        XCTAssertEqual(review.shortShots.first?.primary.gridPositions, 1)
        let map = try XCTUnwrap(nearEnd.timeMap)
        XCTAssertEqual(TimelineReview.sampledTicks(in: 19..<20, map: map), (Int64.max-1)..<Int64.max)
    }

    func testCancellationNeverReturnsAPartialReport() async throws {
        let index = TimelinePresentationIndex(Project())
        let review = try TimelineReview(index: index)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try TimelineReview(index: index)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try review.csv()) { XCTAssertTrue($0 is CancellationError) }
        }
        try await task.value
    }
}
