import Foundation
import XCTest
@testable import EditingCore

final class TimelinePresentationIndexTests: XCTestCase {
    func testHalfOpenQueriesAndRealGaps() throws {
        let id = UUID()
        let clips = [Clip(assetID: id, sourceDurationTicks: 60, timelineStartTicks: 80),
                     Clip(assetID: id, sourceDurationTicks: 50, timelineStartTicks: 10),
                     Clip(assetID: id, sourceDurationTicks: 40, track: 7)]
        let index = TimelinePresentationIndex(Project(clips: clips))
        XCTAssertEqual(index.duration, 140)
        XCTAssertEqual(index.lanes.map(\.track), [0, 7])
        let first = index.lanes[0]
        XCTAssertEqual(first.gaps.map(\.range), [0..<10, 60..<80])
        XCTAssertEqual(index.lanes[1].gaps.map(\.range), [40..<140])
        XCTAssertTrue(first.entries(in: 60..<80).isEmpty)
        XCTAssertTrue(first.entries(in: 50..<50).isEmpty)
        XCTAssertEqual(first.entries(in: 59..<81).map(\.id), [clips[1].id, clips[0].id])
        XCTAssertEqual(index.adjacent(to: 40, forward: true), 60)
        XCTAssertEqual(index.adjacent(to: 40, forward: false), 10)
        XCTAssertNil(index.adjacent(to: 140, forward: true))
        XCTAssertNil(index.adjacent(to: 0, forward: false))
    }
}
