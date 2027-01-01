// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundPlaylistPlaybackTests: XCTestCase {
    func testOrderedAdvanceRequiresExactTicketAndSkipsMissingSounds() throws {
        let ids = (0..<5).map { _ in UUID() }
        var run = try XCTUnwrap(SoundPlaylistPlayback(playlistID: UUID(), membership: ids, order: ids))
        let first = run.ticket, live = Set([ids[0], ids[2], ids[3], ids[4]])
        let second = try XCTUnwrap(run.move(.forward, after: first, membership: ids, available: live))
        XCTAssertEqual(second.soundID, ids[2])
        XCTAssertNil(run.move(.forward, after: first, membership: ids, available: live))
        XCTAssertEqual(run.ticket, second)
        let previous = try XCTUnwrap(run.move(.backward, after: second, membership: ids, available: live))
        XCTAssertEqual(previous.soundID, ids[0]); XCTAssertNotEqual(previous, first)
        XCTAssertNil(run.move(.forward, after: first, membership: ids, available: live))
        XCTAssertNil(run.move(.forward, after: previous, membership: Array(ids.reversed()), available: live))
        XCTAssertEqual(run.ticket, previous)
    }

    func testExplicitShuffleIsPermutationAndStopsAtEndWithoutWrapping() throws {
        let a = UUID(), b = UUID(), c = UUID(), id = UUID()
        let members = [a,b,c]
        XCTAssertNil(SoundPlaylistPlayback(playlistID: id, membership: members, order: []))
        XCTAssertNil(SoundPlaylistPlayback(playlistID: id, membership: members, order: [a,a]))
        XCTAssertNil(SoundPlaylistPlayback(playlistID: id, membership: members, order: [a,UUID()]))
        var run = try XCTUnwrap(SoundPlaylistPlayback(playlistID: id, membership: members, order: [c,a,b]))
        XCTAssertEqual(run.ticket.soundID, c)
        let second = try XCTUnwrap(run.move(.forward, after: run.ticket, membership: members, available: Set(members)))
        XCTAssertEqual(second.soundID, a)
        let third = try XCTUnwrap(run.move(.forward, after: second, membership: members, available: Set(members)))
        XCTAssertEqual(third.soundID, b)
        XCTAssertNil(run.move(.forward, after: third, membership: members, available: Set(members)))
        XCTAssertEqual(run.ticket, third)
    }
}
