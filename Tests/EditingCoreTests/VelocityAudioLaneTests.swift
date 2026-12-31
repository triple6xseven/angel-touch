import XCTest
@testable import EditingCore

final class VelocityAudioLaneTests: XCTestCase {
    func testScaledUnityAndOrdinaryStayIndependent() throws {
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 150))
        let unit = try XCTUnwrap(VelocityPiece(sourceTicks: 300, timelineTicks: 300))
        let fixture = [slow, fast, unit]
        XCTAssertEqual(fixture.enumerated().map { VelocityAudioLane.route(piece: $0.element, index: $0.offset) },
                       [.variableScaledEven, .variableScaledOdd, .variableUnity])
        XCTAssertEqual(VelocityAudioLane.route(piece:nil,index:0), .ordinary)
    }
    func testBoundedSlotsAndAdjacentDifferentScaledRatesNeverShareLane() throws {
        let slow = try XCTUnwrap(VelocityPiece(sourceTicks: 100, timelineTicks: 200))
        let fast = try XCTUnwrap(VelocityPiece(sourceTicks: 100, timelineTicks: 50))
        let unit = try XCTUnwrap(VelocityPiece(sourceTicks: 100, timelineTicks: 100))
        var sequence: [VelocityPiece] = []
        for index in 0..<VelocityPlan.maximumPieces {
            if index % 5 == 4 { sequence.append(unit) }
            else if index % 3 == 0 { sequence.append(slow) }
            else { sequence.append(fast) }
        }
        let lanes = sequence.enumerated().map { VelocityAudioLane.route(piece: $0.element, index: $0.offset) }
        XCTAssertEqual(Set(lanes).count, 3)
        for i in 1..<lanes.count where sequence[i-1].sourceTicks != sequence[i-1].timelineTicks &&
                                      sequence[i].sourceTicks != sequence[i].timelineTicks {
            XCTAssertNotEqual(lanes[i-1], lanes[i])
        }
        XCTAssertEqual(VelocityAudioLane.allCases.count * 2, 16)
    }
    func testConstantRateIslandsDoNotShareNativeMixedRateTrack() {
        let speeds: [PlaybackSpeed?] = [.double, .half, .quadruple, .quarter, nil, .quarter]
        let lanes = speeds.enumerated().map {
            VelocityAudioLane.route(piece: nil, index: $0.offset, speed: $0.element)
        }
        XCTAssertEqual(Set(lanes).count, 5)
        XCTAssertEqual(lanes[3], lanes[5])
        XCTAssertEqual(lanes[4], .ordinary)
        for index in 1..<lanes.count { XCTAssertNotEqual(lanes[index-1], lanes[index]) }
        XCTAssertFalse(Set(lanes).contains(.variableUnity))
    }
}
