import XCTest
@testable import EditingCore

final class ExactWAVTimelineTests: XCTestCase {
    func testSplitCoalescesAndDifferentSourceOrGapDoesNot() throws {
        let a = UUID(), b = UUID()
        let x = ExactWAVTimeline.Segment(sourceID:a,lane:1,source:0..<16000,target:0..<96000)
        let y = ExactWAVTimeline.Segment(sourceID:a,lane:1,source:16000..<32000,target:96000..<192000)
        let z = ExactWAVTimeline.Segment(sourceID:b,lane:1,source:0..<16000,target:192000..<240000)
        let plan = try XCTUnwrap(ExactWAVTimeline(duration:240000,segments:[y,z,x],sourceLengths:[a:32000,b:16000]))
        XCTAssertEqual(plan.segments.count,2)
        XCTAssertEqual(plan.segments.first?.source,0..<32000)
        XCTAssertEqual(plan.segments.first?.target,0..<192000)
        XCTAssertNil(ExactWAVTimeline(duration:240000,segments:[x,x],sourceLengths:[a:32000]))
        XCTAssertNil(ExactWAVTimeline(duration:240000,segments:[x,y],sourceLengths:[a:31999]))
        XCTAssertNil(ExactWAVTimeline(duration:ExactWAVTimeline.maximumFrames+1,segments:[x],sourceLengths:[a:32000]))
    }

    func testActualMissingTailRenderedAndGapsRequireNoSourceRead() throws {
        let id = UUID()
        let a = ExactWAVTimeline.Segment(sourceID:id,lane:1,source:0..<32000,target:19200..<67200)
        let b = ExactWAVTimeline.Segment(sourceID:id,lane:2,source:0..<16000,target:96000..<192000)
        let plan = try XCTUnwrap(ExactWAVTimeline(duration:240000,segments:[a,b],sourceLengths:[id:32000]))
        for preserve in [false,true] {
            var stream = try ExactWAVTimelineStream(graph:plan,preserve:preserve)
            var cursor: Int64 = 0
            var tail = [Float]()
            while cursor < plan.duration {
                let end = min(plan.duration,cursor+4096)
                let pcm = try stream.render(cursor..<end) { source, range in
                    XCTAssertEqual(source,id)
                    XCTAssertGreaterThanOrEqual(range.lowerBound,0)
                    XCTAssertLessThanOrEqual(range.upperBound,32000)
                    return range.map { Float(sin(2 * .pi * 440 * Double($0) / 16000) * 0.4) }
                }
                XCTAssertEqual(pcm.count,Int(end-cursor)*2)
                for frame in cursor..<end {
                    let l = pcm[Int(frame-cursor)*2]
                    if frame < 19200 || (67200..<96000).contains(frame) || frame >= 192000 { XCTAssertEqual(l,0) }
                    if (191349..<192000).contains(frame) { tail.append(l) }
                }
                cursor = end
            }
            XCTAssertEqual(stream.cursor,240000)
            XCTAssertEqual(tail.count,651)
            XCTAssertGreaterThan(tail.map(abs).max() ?? 0,0.2)
            XCTAssertThrowsError(try stream.render(0..<1) { _,_ in [] })
        }
    }

    func testMissingSourceAndImpossiblePitchIslandFailClosed() throws {
        let id = UUID()
        let a = ExactWAVTimeline.Segment(sourceID:id,lane:1,source:0..<16000,target:0..<96000)
        let plan = try XCTUnwrap(ExactWAVTimeline(duration:96000,segments:[a],sourceLengths:[id:16000]))
        var stream = try ExactWAVTimelineStream(graph:plan,preserve:true)
        XCTAssertThrowsError(try stream.render(0..<4096) { _,_ in [] })
        XCTAssertThrowsError(try stream.render(0..<4096) { _,r in Array(repeating:0,count:r.count) }) {
            XCTAssertEqual($0 as? PitchPreservingPCMStream.Failure,.invalidState)
        }
        let tiny = ExactWAVTimeline.Segment(sourceID:id,lane:1,source:0..<100,target:0..<600)
        let short = try XCTUnwrap(ExactWAVTimeline(duration:600,segments:[tiny],sourceLengths:[id:16000]))
        XCTAssertThrowsError(try ExactWAVTimelineStream(graph:short,preserve:true))
    }
}
