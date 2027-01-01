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

    func testDrawnPointBoundaryAndHitShareExactGeometry() throws {
        let a = UUID(), b = UUID()
        for origin: Int64 in [0, 9_007_199_254_741_000] {
            let ruler = try XCTUnwrap(VisionCueRuler(drafts: [
                .init(id: a, text: "A", start: origin, duration: 220),
                .init(id: b, text: "B", start: origin + 220, duration: 380)], range: origin..<(origin + 600)))
            // Old inverse quantization selected 219 at the drawn 220 joint.
            let formerTick = Int64((143.0 / 390.0 * 600).rounded(.down))
            XCTAssertEqual(formerTick, 219)
            XCTAssertEqual(ruler.uniqueRow(at: origin + formerTick), a)
            let left = try XCTUnwrap(ruler.bounds(of: ruler.spans[0], width: 390))
            let right = try XCTUnwrap(ruler.bounds(of: ruler.spans[1], width: 390))
            XCTAssertEqual(left.upperBound, right.lowerBound)
            XCTAssertEqual(right.lowerBound, 143, accuracy: 1e-12)
            XCTAssertEqual(ruler.hit(position: right.lowerBound, width: 390), b)
            XCTAssertEqual(ruler.hit(position: right.lowerBound.nextDown, width: 390), a)
            XCTAssertNil(ruler.hit(position: 390, width: 390))
            XCTAssertNil(ruler.hit(position: -.infinity, width: 390))
            XCTAssertNil(ruler.hit(position: 0, width: 0))
        }
        let overlap = try XCTUnwrap(VisionCueRuler(drafts: [
            .init(id: a, text: "A", start: 10, duration: 30),
            .init(id: b, text: "B", start: 30, duration: 20)], range: 0..<100))
        XCTAssertNil(overlap.hit(position: 35, width: 100))
        XCTAssertNil(overlap.hit(position: 7, width: 100))
        XCTAssertEqual(overlap.hit(position: 40, width: 100), b)
    }

    func testDeletedDraftIDDoesNotBecomeAnotherRowAtSameIndex() throws {
        let a=UUID(),b=UUID()
        let ruler=try XCTUnwrap(VisionCueRuler(drafts:[.init(id:b,text:"B",start:50,duration:10)],range:0..<100))
        XCTAssertEqual(ruler.spans.map(\.id),[b])
        XCTAssertFalse(ruler.spans.contains(where:{$0.id==a}))
        XCTAssertEqual(ruler.adjacent(to:nil,forward:true),b)
    }
}
