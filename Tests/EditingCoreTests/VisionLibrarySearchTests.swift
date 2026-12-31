// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionLibrarySearchTests: XCTestCase {
    struct Row { let title:String;let count:Int?;let media:[MediaAsset] }
    private func page(_ rows:[Row],_ query:String,_ scope:VisionLibraryScope,_ limit:Int)->VisionLibrarySearch.Page {
        VisionLibrarySearch.page(rows:rows,query:query,scope:scope,limit:limit,title:{ $0.title },clipCount:{$0.count},references:{$0.media})
    }
    func testLateMatchIsNotLostBeforePaging() {
        let rows=(0..<1000).map { i in Row(title:"Project \(i)",count:1,media:(0..<10).map {
            MediaAsset(filename:"\(i)-\($0).mov",kind:.video,durationTicks:600)
        }) }
        var reads=0
        let hit=VisionLibrarySearch.page(rows:rows,query:"999-9.mov",scope:.all,limit:24,title:{$0.title},clipCount:{$0.count},references:{ reads+=1;return $0.media })
        XCTAssertEqual(reads,1000);XCTAssertEqual(hit.total,1)
        XCTAssertEqual(hit.rows.first?.index,999);XCTAssertEqual(hit.rows.first?.matchingFilename,"999-9.mov")
    }
    func testSameReferenceMustSatisfyMediaTypeAndFilename() {
        let row=Row(title:"Edit",count:2,media:[
            MediaAsset(filename:"cat.mov",kind:.video,durationTicks:600),
            MediaAsset(filename:"music.wav",kind:.audio,durationTicks:600)])
        XCTAssertEqual(page([row],"cat",.audio,20).total,0)
        XCTAssertEqual(page([row],"music",.audio,20).total,1)
        XCTAssertEqual(page([row],"edit",.audio,20).total,1)
    }
    func testRecoveryIsNotEmptyProjectAndPageOrderIsStable() {
        let rows=[Row(title:"Unreadable",count:nil,media:[]),Row(title:"Empty",count:0,media:[]),Row(title:"Another",count:1,media:[])]
        XCTAssertEqual(page(rows,"",.recovery,24).rows.map(\.index),[0])
        XCTAssertEqual(page(rows,"",.all,2).rows.map(\.index),[0,1])
        XCTAssertEqual(page(rows,"",.all,2).total,3)
    }
    func testEmptyAllFastPathDoesNotReadMedia() {
        var calls=0
        let rows=[Row(title:"One",count:1,media:[])]
        let result=VisionLibrarySearch.page(rows:rows,query:" ",scope:.all,limit:1,title:{$0.title},clipCount:{$0.count},references:{ calls+=1;return $0.media })
        XCTAssertEqual(calls,0);XCTAssertEqual(result.total,1)
    }
}
