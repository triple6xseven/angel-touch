// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundTimelineAdmissionTests: XCTestCase {
    private func item(_ n: Int, bytes: Int64 = 20) throws -> SoundShelf.Item {
        try .init(id:UUID(),title:"Local sound \(n)",duration:2,bytes:bytes,fileExtension:"wav",
                  digest:Data(repeating:UInt8(n),count:32))
    }
    func testExactOrderedAdmissionAndNoSilentTruncation() throws {
        let a=try item(1),b=try item(2),c=try item(3)
        let request=try SoundTimelineAdmission([c,a,b])
        XCTAssertEqual(request.items,[c,a,b])
        XCTAssertEqual(request.bytes,60)
        XCTAssertNoThrow(try request.validate(available:[a,b,c]))
        XCTAssertThrowsError(try request.validate(available:[a,b])) { XCTAssertEqual($0 as? SoundShelf.Issue,.stale) }
        let renamed=try c.editing(title:"Renamed",tags:[],favorite:false)
        XCTAssertThrowsError(try request.validate(available:[a,b,renamed])) { XCTAssertEqual($0 as? SoundShelf.Issue,.stale) }
        XCTAssertThrowsError(try SoundTimelineAdmission([a,a])) { XCTAssertEqual($0 as? SoundShelf.Issue,.duplicate) }
        XCTAssertThrowsError(try SoundTimelineAdmission([]))
        let maximum=try (1...SoundTimelineAdmission.maximumCount).map{try item($0)}
        XCTAssertNoThrow(try SoundTimelineAdmission(maximum))
        XCTAssertThrowsError(try SoundTimelineAdmission(maximum+[c]))
        let half=SoundTimelineAdmission.maximumBytes/2
        XCTAssertEqual(try SoundTimelineAdmission([item(4,bytes:half),item(5,bytes:half)]).bytes,2*half)
        XCTAssertThrowsError(try SoundTimelineAdmission([item(4,bytes:half),item(5,bytes:half+1)])) {
            XCTAssertEqual($0 as? SoundShelf.Issue,.tooLarge)
        }
    }

    func testAppendPreviewWarnsOnlyForPicturelessTail() throws {
        let picture=MediaAsset(filename:"clip.mov",kind:.video,durationTicks:18_000)
        let video=Clip(assetID:picture.id,sourceDurationTicks:18_000)
        let songs=try (1...2).map { n in
            try SoundShelf.Item(id:UUID(),title:"Song \(n)",duration:60,bytes:20,fileExtension:"wav",digest:Data(repeating:UInt8(n),count:32))
        }
        let batch=try SoundTimelineAdmission(songs)
        let preview=try XCTUnwrap(SoundTimelineDestination(project:Project(assets:[picture],clips:[video])).preview(batch))
        XCTAssertEqual(preview.audioEndTicks,72_000)
        XCTAssertEqual(preview.picturelessTailTicks,54_000)
        let audio=MediaAsset(filename:"old.wav",kind:.audio,durationTicks:12_000)
        let bed=Clip(assetID:audio.id,sourceDurationTicks:12_000,timelineStartTicks:3_000,track:1,playbackSpeed:.double)
        let withBed=Project(assets:[picture,audio],clips:[video,bed])
        let later=try XCTUnwrap(SoundTimelineDestination(project:withBed).preview(batch))
        XCTAssertEqual(later.audioEndTicks,81_000)
        XCTAssertEqual(later.picturelessTailTicks,63_000)
        let short=try SoundTimelineAdmission([item(3)])
        XCTAssertEqual(SoundTimelineDestination(project:withBed).preview(short)?.picturelessTailTicks,0)
        XCTAssertEqual(SoundTimelineDestination(project:Project(assets:[audio],clips:[bed])).preview(batch)?.picturelessTailTicks,0)
        let huge=SoundTimelineDestination(audioLaneEndTicks:Int64.max,pictureEndTicks:18_000)
        XCTAssertNil(huge.preview(batch))
    }

    func testOrderedAudioAppendIsOneHistoryEdgeAndLeavesOtherLanes() throws {
        let media=MediaAsset(filename:"current.wav",kind:.audio,durationTicks:1200)
        let picture=MediaAsset(filename:"clip.mov",kind:.video,durationTicks:600)
        let existing=Clip(assetID:media.id,sourceDurationTicks:1200,timelineStartTicks:100,track:1,playbackSpeed:.double)
        let video=Clip(assetID:picture.id,sourceDurationTicks:600)
        let original=Project(assets:[media,picture],clips:[existing,video])
        var history=try ProjectHistory(original)
        let a=MediaAsset(filename:"a.wav",kind:.audio,durationTicks:400)
        let b=MediaAsset(filename:"b.wav",kind:.audio,durationTicks:200)
        let plan=try ImportBatch.append([b,a],to:original)
        try history.edit { $0=plan.project }
        let new=history.current.clips.filter { plan.appended.contains($0.id) }
            .sorted { $0.timelineStartTicks<$1.timelineStartTicks }
        XCTAssertEqual(new.map(\.assetID),[b.id,a.id])
        XCTAssertEqual(new.map(\.timelineStartTicks),[700,900])
        XCTAssertTrue(history.current.clips.contains(existing))
        XCTAssertTrue(history.current.clips.contains(video))
        let edited=history.current
        history.undo(); XCTAssertEqual(history.current,original); XCTAssertFalse(history.canUndo)
        history.redo(); XCTAssertEqual(history.current,edited)
    }
}
