// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionCueRulerTests:XCTestCase {
    func testEditedTextAndStableDraftIDsAreUsedOnHalfOpenRuler() throws {
        let a=UUID(),b=UUID()
        let ruler=try XCTUnwrap(VisionCueRuler(drafts:[
            .init(id:a,text:"hello",start:100,duration:100),
            .init(id:b,text:"world",start:200,duration:100)],range:120..<260))
        XCTAssertEqual(ruler.spans.map(\.range),[120..<200,200..<260])
        XCTAssertEqual(ruler.spans.map(\.text),["hello","world"])
        XCTAssertTrue(ruler.spans.allSatisfy(\.clipped))
        XCTAssertEqual(ruler.uniqueRow(at:199),a);XCTAssertEqual(ruler.uniqueRow(at:200),b)
        XCTAssertNil(ruler.uniqueRow(at:260))
        XCTAssertEqual(ruler.adjacent(to:a,forward:true),b)
        XCTAssertNil(ruler.adjacent(to:b,forward:true))
    }

    func testOverlapsGapsAndOverflowNeverInventSelection() throws {
        let a=UUID(),b=UUID()
        let ruler=try XCTUnwrap(VisionCueRuler(drafts:[
            .init(id:a,text:"a",start:10,duration:20),.init(id:b,text:"b",start:20,duration:20),
            .init(id:UUID(),text:"bad",start:Int64.max,duration:2)],range:0..<60))
        XCTAssertEqual(ruler.spans.count,2)
        XCTAssertNil(ruler.uniqueRow(at:25));XCTAssertNil(ruler.uniqueRow(at:45))
        XCTAssertNil(ruler.hit(fraction:1));XCTAssertNil(ruler.hit(fraction:.nan))
        XCTAssertEqual(ruler.uniqueRow(at:10),a)
    }

    func testDeletedDraftIDDoesNotBecomeAnotherRowAtSameIndex() throws {
        let a=UUID(),b=UUID()
        let ruler=try XCTUnwrap(VisionCueRuler(drafts:[.init(id:b,text:"B",start:50,duration:10)],range:0..<100))
        XCTAssertEqual(ruler.spans.map(\.id),[b])
        XCTAssertFalse(ruler.spans.contains(where:{$0.id==a}))
        XCTAssertEqual(ruler.adjacent(to:nil,forward:true),b)
    }
}
