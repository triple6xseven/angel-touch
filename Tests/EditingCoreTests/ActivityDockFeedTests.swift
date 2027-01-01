// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class ActivityDockFeedTests: XCTestCase {
    private typealias Feed = ActivityDockFeed
    private typealias Status = ActivityDockFeed.CropStatus
    private let epoch = UUID()
    private let movie = Feed.Signal(slot: .exports, token: "movie", phase: .working)
    private let scan = Feed.Signal(slot: .scan, token: "current", phase: .working, completed: 3, total: 4)
    private let warning = Feed.Signal(slot: .scanNotice, token: "warning", phase: .warning)

    func testEmptyAndSingleRouteCannotInventOtherWork() {
        let empty = Feed(scope: epoch, items: [])
        XCTAssertNil(empty.next(after: scan.id))
        XCTAssertNil(empty.focus)
        XCTAssertFalse(empty.accepts(scan.id, from: epoch))
        let single = Feed(scope: epoch, items: [scan], pinned: warning.id)
        XCTAssertEqual(single.focus, scan.id)
        XCTAssertEqual(single.next(after: scan.id), scan.id)
    }

    func testPinnedChoiceSurvivesProgressWhileWarningBadgeStaysVisible() {
        let first = Feed(scope: epoch, items: [movie, scan, warning])
        XCTAssertEqual(first.items.map(\.id), [warning.id, movie.id, scan.id])
        XCTAssertEqual(first.focus, warning.id)
        XCTAssertEqual(first.next(after: nil), warning.id)
        XCTAssertEqual(first.next(after: scan.id), warning.id)
        XCTAssertEqual(first.next(after: warning.id), movie.id)
        let progress = Feed.Signal(slot: .scan, token: "current", phase: .working, completed: 4, total: 4)
        let pinned = Feed(scope: epoch, items: [movie, progress, warning], pinned: scan.id)
        XCTAssertEqual(pinned.focus, scan.id)
        XCTAssertEqual(pinned.warnings, 1)
        XCTAssertEqual(pinned.items.last?.count?.fraction, 1)
        XCTAssertTrue(pinned.accepts(scan.id, from: epoch))
    }

    func testReplacingAnOperationInvalidatesItsConfirmationAndPin() {
        let replacement = Feed.Signal(slot: .scan, token: "next", phase: .working)
        let feed = Feed(scope: epoch, items: [movie, scan, replacement], pinned: scan.id)
        XCTAssertEqual(feed.items, [movie, replacement])
        XCTAssertFalse(feed.accepts(scan.id, from: epoch))
        XCTAssertFalse(feed.accepts(replacement.id, from: UUID()))
        XCTAssertEqual(feed.focus, movie.id)
        XCTAssertNotEqual(replacement.id, Feed.ID(slot: .notice, token: "next"))
    }

    func testNoFakePercentForWaitingSavingOrInconsistentMeasurements() {
        XCTAssertNil(movie.count)
        XCTAssertEqual(scan.count?.fraction, 0.75)
        XCTAssertEqual(Feed.Count(0, of: .max)?.fraction, 0)
        XCTAssertNil(Feed.Count(-1, of: 12))
        XCTAssertNil(Feed.Count(nil, of: 12))
        XCTAssertNil(Feed.Count(12, of: nil))
        XCTAssertNil(Feed.Count(0, of: 0))
        XCTAssertNil(Feed.Count(.max, of: 6))
        for phase in [Feed.Phase.warning, .info, .paused, .ready] {
            XCTAssertNil(Feed.Signal(slot: .notice, token: "N", phase: phase, completed: 1, total: 10).count)
        }
    }

    func testExportPauseAfterCurrentIsNotAStallOrAnUnstartedBatch() {
        func status(_ running: Bool, _ paused: Bool, active: Bool = false,
                    phase: Bool = false, stopping: Bool = false, waiting: Int = 2,
                    ready: Int = 1, issue: Bool = false) -> Feed.ExportStatus {
            .init(running: running, paused: paused, hasActiveJob: active,
                  hasActivePhase: phase, stopping: stopping, waiting: waiting, ready: ready, hasIssue: issue)
        }
        for active in [status(true, true, active: true), status(true, true, phase: true),
                       status(true, true, stopping: true), status(true, false)] {
            XCTAssertTrue(active.isWorking)
            XCTAssertFalse(active.heldPause)
            XCTAssertEqual(active.phase, .working)
        }
        let held = status(true, true)
        XCTAssertTrue(held.heldPause)
        XCTAssertFalse(held.isWorking)
        XCTAssertEqual(held.phase, .paused)
        XCTAssertEqual(held.waiting, 2)
        let staged = status(false, true)
        XCTAssertFalse(staged.heldPause)
        XCTAssertFalse(staged.isWorking)
        XCTAssertEqual(staged.phase, .paused)
        let failedPause = status(true, true, issue: true)
        XCTAssertTrue(failedPause.heldPause)
        XCTAssertFalse(failedPause.isWorking)
        XCTAssertEqual(failedPause.phase, .warning)
        let drained = status(false, false, waiting: 0)
        XCTAssertFalse(drained.isWorking)
        XCTAssertFalse(drained.heldPause)
        XCTAssertEqual(drained.phase, .ready)
        XCTAssertNil(status(false, false, waiting: 0, ready: 0).phase)
    }

    func testCropProgressPauseAndMixedResultsStayDistinct() throws {
        func state(_ batch: FastCropBatch?, _ running: Bool = false, saving: Bool = false) -> Status? {
            Status(batch: batch, running: running, saving: saving, hasIssue: false)
        }
        XCTAssertNil(state(nil))
        XCTAssertEqual(Status(batch: nil, running: false, saving: false, hasIssue: true)?.phase, .warning)
        XCTAssertNil(state(nil, true)?.count)
        var batch = try XCTUnwrap(FastCropBatch(count: 3))
        let ids = batch.items.map(\.id)
        XCTAssertEqual(state(batch)?.phase, .paused)
        XCTAssertTrue(batch.markStaged(ids[0], bytes: 42))
        XCTAssertTrue(batch.markNoBorder(ids[0]))
        XCTAssertTrue(batch.markStaged(ids[1], bytes: 42))
        XCTAssertTrue(batch.markCropped(ids[1], rect: PixelRect(x: 0, y: 1, width: 10, height: 8), width: 10, height: 10))
        let busy = try XCTUnwrap(state(batch, true))
        XCTAssertTrue(busy.canPause)
        XCTAssertEqual(busy.count, Feed.Count(2, of: 3))
        XCTAssertEqual(busy.ready, 1)
        XCTAssertEqual(state(batch)?.phase, .paused)
        XCTAssertTrue(batch.markFailed(ids[2]))
        XCTAssertEqual(state(batch)?.failed, 1)
        XCTAssertEqual(state(batch)?.phase, .warning)
        XCTAssertTrue(batch.beginSaving([ids[1]]))
        XCTAssertNil(state(batch, saving: true)?.count)
        XCTAssertEqual(state(batch, saving: true)?.phase, .working)
        XCTAssertEqual(state(batch)?.uncertain, true)
        batch.recoverInterruptedSave()
        XCTAssertEqual(state(batch)?.phase, .warning)
        XCTAssertEqual(state(batch)?.ready, 0)
        XCTAssertEqual(state(batch)?.uncertain, true)
    }

    func testFinishedCropDropsOutOnlyAfterAllWorkIsHandled() throws {
        var batch = try XCTUnwrap(FastCropBatch(count: 1))
        let id = batch.items[0].id
        XCTAssertTrue(batch.markStaged(id, bytes: 24))
        XCTAssertTrue(batch.markCropped(id, rect: PixelRect(x: 0, y: 1, width: 12, height: 8), width: 12, height: 10))
        XCTAssertEqual(Status(batch: batch, running: false, saving: false, hasIssue: false)?.phase, .ready)
        XCTAssertTrue(batch.beginSaving([id]))
        XCTAssertTrue(batch.finishSaving([id], success: true))
        XCTAssertNil(Status(batch: batch, running: false, saving: false, hasIssue: false))
    }
    func testAllNoBorderStaysDiscoverableWithoutClaimingSavedCopies() throws {
        var batch = try XCTUnwrap(FastCropBatch(count: 2))
        for id in batch.items.map(\.id) {
            XCTAssertTrue(batch.markStaged(id, bytes: 42))
            XCTAssertTrue(batch.markNoBorder(id))
        }
        let status = try XCTUnwrap(Status(batch: batch, running: false, saving: false, hasIssue: false))
        XCTAssertEqual(status.phase, .info)
        XCTAssertEqual(status.noBorder, 2)
        XCTAssertEqual(status.ready, 0)
        XCTAssertEqual(status.failed, 0)
        XCTAssertNil(status.count)
        XCTAssertFalse(status.canPause)
        XCTAssertEqual(batch.scannedCount, 2)
        XCTAssertEqual(batch.resolvedCount, 2)
    }
}
