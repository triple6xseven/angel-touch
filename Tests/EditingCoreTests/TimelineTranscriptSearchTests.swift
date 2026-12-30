// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class TimelineTranscriptSearchTests: XCTestCase {
    func testSearchUsesProjectedCueGroupsAfterSplitVelocityAndRepetition()throws {
        let asset=MediaAsset(filename:"dialogue.mov",kind:.video,durationTicks:1200,captionCues:[
            .init(startTicks:0,durationTicks:600,text:"Привет\nМир Café"),
            .init(startTicks:600,durationTicks:600,text:"Unrelated")])
        let rate=try XCTUnwrap(VelocityPlan(pieces:[try XCTUnwrap(VelocityPiece(sourceTicks:300,timelineTicks:150)),
            try XCTUnwrap(VelocityPiece(sourceTicks:300,timelineTicks:600))]))
        let edited=Clip(assetID:asset.id,sourceStartTicks:100,sourceDurationTicks:600,timelineStartTicks:300,velocityPlan:rate)
        let repeated=Clip(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:100,track:1)
        var project=Project(assets:[asset],clips:[edited,repeated])
        try project.validate();try project.split(clipID:edited.id,atTimelineTick:450)
        let original=project
        let projected=try CaptionTimeline.projected(project:project)
        let expected=projected.filter{$0.text.contains("Привет")}
        XCTAssertEqual(expected.count,3)
        let search=try TimelineTranscriptSearch(project:project)
        let first=try search.search("ПРИВЕТ   мир cafe\u{301}",limit:1)
        XCTAssertEqual(first.hits.map(\.cue),Array(expected.prefix(1)))
        let cursor=try XCTUnwrap(first.next)
        let rest=try search.search("привет мир CAFE",after:cursor,limit:2)
        XCTAssertEqual(rest.hits.map(\.cue),Array(expected.dropFirst()))
        XCTAssertNil(rest.next)
        XCTAssertEqual(first.hits.map(\.ordinal)+rest.hits.map(\.ordinal),[0,1,2])
        XCTAssertEqual(project,original)
        XCTAssertTrue(try search.search("not present").hits.isEmpty)
        XCTAssertTrue(try search.search(" \n ").hits.isEmpty)
        XCTAssertThrowsError(try search.search("different",after:cursor)) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.staleCursor)}
        let fresh=try TimelineTranscriptSearch(project:project)
        XCTAssertThrowsError(try fresh.search("привет мир cafe",after:cursor)) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.staleCursor)}
        XCTAssertThrowsError(try search.search(String(repeating:"a",count:513))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.queryTooLong)}
        XCTAssertThrowsError(try search.search("a",limit:0)) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.invalidPageSize)}
    }

    func testUnknownClearedAndReversedIntervalsRemainHonest()throws {
        let a=MediaAsset(filename:"unknown.wav",kind:.audio,durationTicks:600)
        let b=MediaAsset(filename:"cleared.wav",kind:.audio,durationTicks:600,captionCues:[])
        let none=try TimelineTranscriptSearch(project:Project(assets:[a,b],clips:[.init(assetID:a.id,sourceDurationTicks:600),.init(assetID:b.id,sourceDurationTicks:600,track:1)]))
        XCTAssertEqual(none.cueCount,0)
        XCTAssertTrue(try none.search("word").hits.isEmpty)
        let source=MediaAsset(filename:"take.mov",kind:.video,durationTicks:1200,captionCues:[.init(startTicks:0,durationTicks:600,text:"first word then last")])
        let reverse=Clip(assetID:source.id,sourceDurationTicks:600,reversed:true)
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:[source],clips:[reverse]))) {XCTAssertEqual($0 as? CaptionTimelineError,.reversedCaption)}
        // A clipped cue can retain words outside the edited source interval;
        // search returns only its known projected group, never word timing.
        let trim=Clip(assetID:source.id,sourceStartTicks:500,sourceDurationTicks:100,timelineStartTicks:20)
        let search=try TimelineTranscriptSearch(project:Project(assets:[source],clips:[trim]))
        XCTAssertEqual(try search.search("first word").hits.first?.cue,.init(startTicks:20,durationTicks:100,text:"first word then last"))
    }

    func testOverBudgetDoesNotSilentlyReturnPartialIndex()throws {
        let asset=MediaAsset(filename:"long.mov",kind:.video,durationTicks:4096,captionCues:(0..<4096).map{.init(startTicks:Int64($0),durationTicks:1,text:"cue")})
        let clips=(0..<3).map{Clip(assetID:asset.id,sourceDurationTicks:4096,timelineStartTicks:Int64($0*4096))}
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:[asset],clips:clips))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
    }
}
