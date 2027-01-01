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
        XCTAssertEqual(expected,[.init(startTicks:100,durationTicks:600,text:"Привет\nМир Café",track:1),
                                 .init(startTicks:300,durationTicks:150,text:"Привет\nМир Café"),
                                 .init(startTicks:450,durationTicks:400,text:"Привет\nМир Café")])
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
        XCTAssertTrue(try search.search("Café Unrelated").hits.isEmpty)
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

    func testPreflightAndRetainedPayloadBudgets()throws {
        let noCaptions=MediaAsset(filename:"silent.mov",kind:.video,durationTicks:1)
        let tooManyClips=(0...TimelineTranscriptSearch.maximumClips).map{Clip(assetID:noCaptions.id,sourceDurationTicks:1,timelineStartTicks:Int64($0))}
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:[noCaptions],clips:tooManyClips))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
        let manyAssets=(0...TimelineTranscriptSearch.maximumAssets).map{MediaAsset(filename:"asset-\($0).mov",kind:.video,durationTicks:1)}
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:manyAssets))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
        let unused=(0..<9).map{n in MediaAsset(filename:"unused-\(n).mov",kind:.video,durationTicks:4096,captionCues:(0..<4096).map{.init(startTicks:Int64($0),durationTicks:1,text:"x")})}
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:unused))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
        let fullText=String(repeating:"A",count:1024)
        let unusedText=(0..<5).map{n in MediaAsset(filename:"unused-text-\(n).mov",kind:.video,durationTicks:4096,captionCues:(0..<4096).map{.init(startTicks:Int64($0),durationTicks:1,text:fullText)})}
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:unusedText))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
        let large=MediaAsset(filename:"large.mov",kind:.video,durationTicks:4096,captionCues:(0..<4096).map{.init(startTicks:Int64($0),durationTicks:1,text:fullText)})
        let a=Clip(assetID:large.id,sourceDurationTicks:4096),b=Clip(assetID:large.id,sourceDurationTicks:4096,timelineStartTicks:4096)
        XCTAssertEqual(try TimelineTranscriptSearch(project:Project(assets:[large],clips:[a])).cueCount,4096)
        // 8192 projected cues fit the count, but not the original + normalized payload.
        XCTAssertThrowsError(try TimelineTranscriptSearch(project:Project(assets:[large],clips:[a,b]))) {XCTAssertEqual($0 as? TimelineTranscriptSearchError,.budgetExceeded)}
    }

    func testCollapsedProjectionWorkIsBoundedWithoutChargingTrimmedAwayCues() throws {
        let source = MediaAsset(filename: "w.mov", kind: .video, durationTicks: 16_388,
            captionCues: (0..<4096).map { CaptionCue(startTicks: Int64($0 * 4 + 1), durationTicks: 1, text: "gap") })
        let clips = (0..<17).map { Clip(assetID: source.id, sourceDurationTicks: 16_384,
            timelineStartTicks: Int64($0 * 4096), playbackSpeed: .quadruple) }
        let project = Project(assets: [source], clips: clips)
        XCTAssertEqual(try TimelineTranscriptSearch(project: Project(assets: [source], clips: Array(clips.prefix(16)))).cueCount, 0)
        XCTAssertTrue(try CaptionTimeline.projected(project: project).isEmpty)
        XCTAssertThrowsError(try TimelineTranscriptSearch(project: project)) {
            XCTAssertEqual($0 as? TimelineTranscriptSearchError, .budgetExceeded)
        }
        let tail = (0..<17).map { Clip(assetID: source.id, sourceStartTicks: 16_384, sourceDurationTicks: 4,
            timelineStartTicks: Int64($0), playbackSpeed: .quadruple) }
        XCTAssertEqual(try TimelineTranscriptSearch(project: Project(assets: [source], clips: tail)).cueCount, 0)
    }

    func testCancelledPrepareAndQueryReturnNoPartialResults()async throws {
        let empty=Project(),index=try TimelineTranscriptSearch(project:empty)
        let cancelled=await Task.detached {
            withUnsafeCurrentTask {$0?.cancel()}
            var build=false,query=false
            do {_=try TimelineTranscriptSearch(project:empty)} catch is CancellationError {build=true} catch {}
            do {_=try index.search("word")} catch is CancellationError {query=true} catch {}
            return build && query
        }.value
        XCTAssertTrue(cancelled)
    }

}
