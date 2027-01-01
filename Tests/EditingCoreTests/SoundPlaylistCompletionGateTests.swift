// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundPlaylistCompletionGateTests: XCTestCase {
    func testFavoriteRefreshHoldsExactlyOneCompletionAndDrainsAfterWork() throws {
        let ids = [UUID(), UUID()]
        var run = try XCTUnwrap(SoundPlaylistPlayback(playlistID: UUID(), membership: ids, order: ids))
        let first = run.ticket
        var gate = SoundPlaylistCompletionGate()
        XCTAssertEqual(gate.receive(first, current: first, permitted: true, work: .catalogue), .wait)
        XCTAssertEqual(gate.receive(first, current: first, permitted: true, work: .catalogue), .wait)
        XCTAssertEqual(gate.drain(current: first, permitted: true, work: .catalogue), .wait)
        XCTAssertEqual(gate.drain(current: first, permitted: true, work: .idle), .advance(first))
        XCTAssertEqual(gate.drain(current: first, permitted: true, work: .idle), .ignore)
        let next = try XCTUnwrap(run.move(.forward, after: first, membership: ids, available: Set(ids)))
        XCTAssertEqual(next.soundID, ids[1])
        XCTAssertEqual(gate.receive(first, current: next, permitted: true, work: .idle), .ignore)
    }

    func testStopSwitchInterruptionAndBlockingWorkNeverResume() throws {
        let ids = [UUID(), UUID()]
        let a = try XCTUnwrap(SoundPlaylistPlayback(playlistID: UUID(), membership: ids, order: ids))
        let b = try XCTUnwrap(SoundPlaylistPlayback(playlistID: UUID(), membership: ids, order: ids))
        var gate = SoundPlaylistCompletionGate()
        for _ in 0..<3 {
            XCTAssertEqual(gate.receive(a.ticket, current: a.ticket, permitted: true, work: .catalogue), .wait)
            XCTAssertEqual(gate.drain(current: a.ticket, permitted: false, work: .idle), .stop)
            XCTAssertEqual(gate.drain(current: a.ticket, permitted: true, work: .idle), .ignore)
        }
        XCTAssertEqual(gate.receive(a.ticket, current: a.ticket, permitted: true, work: .catalogue), .wait)
        gate.cancel()
        XCTAssertEqual(gate.drain(current: nil, permitted: false, work: .idle), .ignore)
        XCTAssertEqual(gate.receive(a.ticket, current: a.ticket, permitted: true, work: .catalogue), .wait)
        XCTAssertEqual(gate.drain(current: b.ticket, permitted: true, work: .idle), .ignore)
        XCTAssertEqual(gate.receive(a.ticket, current: a.ticket, permitted: true, work: .blocking), .stop)
        XCTAssertEqual(gate.drain(current: a.ticket, permitted: true, work: .idle), .ignore)
    }
}
