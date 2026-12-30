// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class ExportQueueStoreTests: XCTestCase {
    private let sourceID = Data(repeating: 1, count: 32)
    private let movieID = Data(repeating: 2, count: 32)

    private func snapshot() throws -> BackgroundExportSnapshot {
        let asset = MediaAsset(filename: "image.png", kind: .image, durationTicks: 600)
        let project = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 600)],
                              canvasWidth: 320, canvasHeight: 180)
        return try BackgroundExportSnapshot(projectKey: "one", project: project)
    }

    private func batch() throws -> ExportQueueStore {
        var queue = ExportQueueStore()
        try queue.enqueue(snapshot(), title: "Test", sourceIdentity: sourceID, presets: [.shorts, .original], availableBytes: .max)
        return queue
    }

    func testBatchFreezesOneSourceAndUsesSeparateCanvasesAndIDs() throws {
        let queue = try batch()
        let first = queue.jobs[0], second = queue.jobs[1]
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.snapshot, second.snapshot)
        XCTAssertEqual(try first.renderProject().canvasWidth, 1080)
        XCTAssertEqual(try first.renderProject().canvasHeight, 1920)
        XCTAssertEqual(try first.renderProject().clips, second.snapshot.project.clips)
        XCTAssertEqual(try second.renderProject(), first.snapshot.project)
        XCTAssertEqual(second.snapshot.project.canvasWidth, 320)
    }

    func testPausedMoveKeepsTheReceiptAndWorkerInPlaceAndClaimsTheRetryNext() throws {
        var queue = try batch()
        let finished = try XCTUnwrap(queue.beginNext())
        try queue.advance(finished.id, to: .rendering)
        try queue.advance(finished.id, to: .checking)
        let file = ExportFileInfo(bytes: 1200, seconds: 1, width: 1080, height: 1920,
                                  codec: "avc1", hasAudio: false, identity: movieID)
        try queue.complete(finished.id, file: file)
        let cancelled = try XCTUnwrap(queue.beginNext())
        try queue.stop(cancelled.id, cancelled: true, reason: nil)
        try queue.enqueue(snapshot(), title: "Next", sourceIdentity: sourceID,
                          presets: [.youtube, .square], availableBytes: .max)
        let active = try XCTUnwrap(queue.beginNext())
        try queue.advance(active.id, to: .rendering)
        try queue.retry(cancelled.id, availableBytes: .max)
        queue.paused = true
        let before = queue.jobs
        let slots = queue.freeSlots
        XCTAssertEqual(before.map(\.status), [.completed, .rendering, .waiting, .retrying])
        try queue.swapWaiting(earlier: before[2].id, later: before[3].id)
        XCTAssertEqual(queue.jobs, [before[0], before[1], before[3], before[2]])
        XCTAssertEqual(queue.freeSlots, slots)
        XCTAssertTrue(queue.paused)
        let reopened = try ExportQueueStore.restore(queue.archive()) { $0.id == finished.id }
        XCTAssertEqual(reopened.jobs.map(\.id), queue.jobs.map(\.id))
        XCTAssertEqual(reopened.jobs.map(\.status), [.completed, .interrupted, .interrupted, .interrupted])
        XCTAssertEqual(reopened.jobs.first?.result, file)
        XCTAssertTrue(reopened.paused)

        try queue.stop(active.id, cancelled: true, reason: nil)
        XCTAssertNil(queue.beginNext())
        queue.paused = false
        XCTAssertEqual(queue.beginNext()?.id, before[3].id)
    }

    func testWaitingMoveRequiresTheSameAdjacentPairInTheDisplayedOrder() throws {
        var queue = try batch()
        try queue.enqueue(snapshot(), title: "Third", sourceIdentity: sourceID,
                          presets: [.square], availableBytes: .max)
        let initial = queue.jobs
        let a = initial[0].id, b = initial[1].id, c = initial[2].id
        for pair in [(a, a), (a, c), (c, b), (a, UUID()), (UUID(), b)] {
            XCTAssertThrowsError(try queue.swapWaiting(earlier: pair.0, later: pair.1))
            XCTAssertEqual(queue.jobs, initial)
        }
        try queue.swapWaiting(earlier: a, later: b)
        XCTAssertThrowsError(try queue.swapWaiting(earlier: a, later: b))
        XCTAssertEqual(queue.jobs, [initial[1], initial[0], initial[2]])
        XCTAssertEqual(queue.beginNext()?.id, b)
        let claimed = queue.jobs
        XCTAssertThrowsError(try queue.swapWaiting(earlier: b, later: a))
        XCTAssertEqual(queue.jobs, claimed)
        try queue.swapWaiting(earlier: a, later: c)
        XCTAssertEqual(queue.jobs, [claimed[0], claimed[2], claimed[1]])
        try queue.remove(c)
        let removed = queue.jobs
        XCTAssertThrowsError(try queue.swapWaiting(earlier: c, later: a))
        try queue.stop(b, cancelled: false, reason: "Synthetic failure")
        XCTAssertThrowsError(try queue.swapWaiting(earlier: b, later: a))
        XCTAssertEqual(queue.jobs.map(\.id), removed.map(\.id))
    }

    func testPauseSerialClaimCancelAndRetryPreserveIdentity() throws {
        var queue = try batch()
        let first = queue.jobs[0], second = queue.jobs[1]
        XCTAssertEqual(queue.beginNext()?.id, first.id)
        XCTAssertNil(queue.beginNext())
        queue.paused = true
        XCTAssertThrowsError(try queue.remove(first.id))
        XCTAssertThrowsError(try queue.advance(second.id, to: .rendering))
        XCTAssertThrowsError(try queue.advance(first.id, to: .checking))
        try queue.advance(first.id, to: .rendering)
        try queue.stop(first.id, cancelled: true, reason: nil)
        XCTAssertNil(queue.beginNext())
        try queue.remove(second.id)
        try queue.retry(first.id, availableBytes: .max)
        XCTAssertEqual(queue.jobs[0].status, .retrying)
        XCTAssertThrowsError(try queue.retry(first.id, availableBytes: .max))
        XCTAssertNotEqual(queue.jobs[0].id, first.id)
        queue.paused = false
        let retry = try XCTUnwrap(queue.beginNext())
        XCTAssertEqual(retry.snapshot, first.snapshot)
        XCTAssertEqual(retry.preset, first.preset)
        XCTAssertThrowsError(try queue.stop(first.id, cancelled: true, reason: nil))
        try queue.stop(retry.id, cancelled: false, reason: "Source missing")
        XCTAssertEqual(queue.jobs.first?.status, .failed)
    }

    func testRelaunchThroughEditorCountsAnExactRetryOnce() throws {
        let asset = MediaAsset(filename: "long.mov", kind: .video, durationTicks: 216_000)
        let project = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 216_000)],
                              canvasWidth: 320, canvasHeight: 180)
        let initial = try BackgroundExportSnapshot(projectKey: "one", project: project)
        var queue = ExportQueueStore()
        try queue.enqueue(initial, title: "Test", sourceIdentity: sourceID, presets: [.original], availableBytes: .max)
        let job = try XCTUnwrap(queue.beginNext())
        try queue.stop(job.id, cancelled: true, reason: nil)
        try queue.retry(job.id, availableBytes: .max, reservingSlots: 1)
        let retry = try XCTUnwrap(queue.jobs.first)
        let repeated = try BackgroundExportSnapshot(projectKey: "one", project: project)
        XCTAssertNotEqual(initial.id, repeated.id)
        // The old two-copy path would demand more than two GiB.
        XCTAssertThrowsError(try queue.enqueue(repeated, title: "Test", sourceIdentity: sourceID,
                                               presets: [.original], availableBytes: .max))
        for (next, identity, preset) in [(repeated, movieID, ExportPreset.original),
                                         (repeated, sourceID, .square),
                                         (try BackgroundExportSnapshot(projectKey: "two", project: project), sourceID, .original)] {
            XCTAssertThrowsError(try queue.submit(next, title: "Test", sourceIdentity: identity,
                                                  presets: [preset], availableBytes: .max))
        }
        XCTAssertThrowsError(try queue.submit(repeated, title: "Test", sourceIdentity: sourceID,
                                              presets: [.original], availableBytes: 1))
        queue.paused = true
        XCTAssertThrowsError(try queue.submit(repeated, title: "Test", sourceIdentity: sourceID,
                                              presets: [.original], availableBytes: .max))
        queue.paused = false
        try queue.submit(repeated, title: "Test", sourceIdentity: sourceID, presets: [.original], availableBytes: .max)
        XCTAssertEqual(queue.jobs, [retry])
        XCTAssertEqual(queue.beginNext()?.snapshot, initial)
    }

    func testSequenceIdentitySurvivesJournalAndDeduplicatesOnlyExactRetry() throws {
        let legacy = try snapshot()
        let a = UUID(), b = UUID()
        let initial = try BackgroundExportSnapshot(projectKey: legacy.projectKey, project: legacy.project, sequenceID: a)
        let repeated = try BackgroundExportSnapshot(projectKey: legacy.projectKey, project: legacy.project, sequenceID: a)
        let other = try BackgroundExportSnapshot(projectKey: legacy.projectKey, project: legacy.project, sequenceID: b)
        XCTAssertEqual(try JSONDecoder().decode(BackgroundExportSnapshot.self, from: JSONEncoder().encode(initial)), initial)
        XCTAssertNil(try JSONDecoder().decode(BackgroundExportSnapshot.self, from: JSONEncoder().encode(legacy)).sequenceID)
        var queue = ExportQueueStore()
        try queue.enqueue(initial, title: "Test", sourceIdentity: sourceID, presets: [.original], availableBytes: .max)
        let job = try XCTUnwrap(queue.beginNext())
        try queue.stop(job.id, cancelled: true, reason: nil)
        try queue.retry(job.id, availableBytes: .max)
        let retry = try XCTUnwrap(queue.jobs.first)
        try queue.submit(repeated, title: "Test", sourceIdentity: sourceID, presets: [.original], availableBytes: .max)
        XCTAssertEqual(queue.jobs, [retry])
        try queue.submit(other, title: "Test", sourceIdentity: sourceID, presets: [.original], availableBytes: .max)
        XCTAssertEqual(queue.jobs.count, 2)
        XCTAssertEqual(queue.jobs.last?.snapshot.sequenceID, b)
    }

    func testOnlyTheMatchingRetryCoversOneRequestedFormat() throws {
        var queue = try batch()
        let job = try XCTUnwrap(queue.beginNext())
        try queue.stop(job.id, cancelled: false, reason: "Retry")
        try queue.retry(job.id, availableBytes: .max)
        let repeated = try BackgroundExportSnapshot(projectKey: job.snapshot.projectKey, project: job.snapshot.project)
        try queue.submit(repeated, title: "Test", sourceIdentity: sourceID,
                         presets: [.shorts, .original, .square], availableBytes: .max)
        XCTAssertEqual(queue.jobs.map(\.preset), [.original, .shorts, .original, .square])
        XCTAssertEqual(queue.jobs.map(\.status), [.waiting, .retrying, .waiting, .waiting])
        XCTAssertEqual(queue.jobs[1].snapshot, job.snapshot)
        XCTAssertEqual(queue.jobs[2].snapshot, repeated)
    }

    func testUnavailableRangeStorageAndBatchLimitFailAtomically() throws {
        let source = try snapshot()
        var queue = ExportQueueStore()
        XCTAssertThrowsError(try queue.enqueue(source, title: "Test", sourceIdentity: sourceID, presets: [.original],
                                               availableBytes: .max, range: 0..<300))
        XCTAssertThrowsError(try queue.enqueue(source, title: "Test", sourceIdentity: sourceID, presets: [.original, .square],
                                               availableBytes: 16))
        XCTAssertThrowsError(try queue.enqueue(source, title: "Test", sourceIdentity: sourceID, presets: [], availableBytes: .max))
        XCTAssertThrowsError(try queue.enqueue(source, title: "Test", sourceIdentity: sourceID,
                                               presets: Array(repeating: .square, count: 100), availableBytes: .max))
        XCTAssertTrue(queue.jobs.isEmpty)
    }

    func testOnlyVerifiedResultCanSurviveLaunch() throws {
        var queue = try batch()
        let job = try XCTUnwrap(queue.beginNext())
        let info = ExportFileInfo(bytes: 32500, seconds: 1, width: 1080, height: 1920,
                                  codec: "avc1", hasAudio: false, identity: movieID)
        XCTAssertThrowsError(try queue.complete(job.id, file: info))
        try queue.advance(job.id, to: .rendering)
        try queue.advance(job.id, to: .checking)
        XCTAssertThrowsError(try queue.complete(job.id, file: .init(bytes: 0, seconds: 1, width: 1080,
                                                                   height: 1920, codec: "avc1", hasAudio: false, identity: movieID)))
        try queue.complete(job.id, file: info)
        XCTAssertNotNil(queue.beginNext())
        let data = try queue.archive()
        let restored = try ExportQueueStore.restore(data) { $0.id == job.id }
        XCTAssertEqual(restored.jobs[0].result, info)
        XCTAssertEqual(restored.jobs[0].status, .completed)
        XCTAssertEqual(restored.jobs[1].status, .interrupted)
        XCTAssertEqual(restored.jobs[0].snapshot, job.snapshot)
        let missing = try ExportQueueStore.restore(data) { _ in false }
        XCTAssertEqual(missing.jobs.map(\.status), [.interrupted, .interrupted])
        XCTAssertNil(missing.jobs[0].result)
        XCTAssertThrowsError(try ExportQueueStore.restore(data.prefix(20)) { _ in true })
    }

    func testNamedPresetsAndWaitingJobsSurviveRelaunchWithoutAutoRun() throws {
        var queue = try batch()
        queue.paused = true
        let preset = try ExportPreset(name: "  Feed  ", width: 960, height: 960)
        try queue.save(preset)
        XCTAssertThrowsError(try queue.save(preset))
        let restored = try ExportQueueStore.restore(queue.archive()) { _ in false }
        XCTAssertEqual(restored.presets.first?.name, "Feed")
        XCTAssertTrue(restored.paused)
        XCTAssertTrue(restored.jobs.allSatisfy { $0.status == .interrupted })
        XCTAssertThrowsError(try ExportPreset(name: "Invalid", width: 1079, height: 1920))
        XCTAssertThrowsError(try ExportPreset(name: "Too large", width: 3840, height: 2160))
        XCTAssertThrowsError(try ExportPreset(name: "\n", width: 640, height: 480))
    }

    func testStagingReservesALaunchSlotWhileDirectBatchCanUseAllSix() throws {
        let captured = try snapshot()
        var queue = ExportQueueStore()
        let five = Array(repeating: ExportPreset.square, count: 5)
        try queue.enqueue(captured, title: "Test", sourceIdentity: sourceID, presets: five,
                          availableBytes: .max, reservingSlots: 1)
        XCTAssertThrowsError(try queue.enqueue(captured, title: "Test", sourceIdentity: sourceID,
                                               presets: [.shorts], availableBytes: .max, reservingSlots: 1))
        XCTAssertEqual(queue.jobs.count, 5)
        try queue.enqueue(captured, title: "Test", sourceIdentity: sourceID, presets: [.original],
                          availableBytes: .max)
        XCTAssertEqual(queue.jobs.count, 6)
        XCTAssertNotNil(queue.beginNext())
    }

    func testRetryCannotReplaceTheOriginalFingerprintOrOccupyLastLaunchSlot() throws {
        var queue = try batch()
        let job = try XCTUnwrap(queue.beginNext())
        try queue.stop(job.id, cancelled: true, reason: nil)
        let captured = try snapshot()
        try queue.enqueue(captured, title: "Other", sourceIdentity: movieID,
                          presets: Array(repeating: .youtube, count: 4), availableBytes: .max)
        XCTAssertThrowsError(try queue.retry(job.id, availableBytes: .max, reservingSlots: 1))
        XCTAssertEqual(queue.jobs.first?.id, job.id)
        try queue.remove(queue.jobs[1].id)
        try queue.retry(job.id, availableBytes: .max, reservingSlots: 1)
        XCTAssertEqual(queue.jobs.last?.sourceIdentity, sourceID)
        XCTAssertEqual(queue.jobs.last?.snapshot, job.snapshot)
    }

    func testInvalidIdentitiesAndInterruptedOwnership() throws {
        var queue = ExportQueueStore()
        XCTAssertThrowsError(try queue.enqueue(snapshot(), title: "Test", sourceIdentity: Data(),
                                               presets: [.square], availableBytes: .max))
        queue = try batch()
        let first = try XCTUnwrap(queue.beginNext())
        try queue.advance(first.id, to: .rendering)
        try queue.advance(first.id, to: .checking)
        XCTAssertThrowsError(try queue.complete(first.id, file: .init(bytes: 32_500, seconds: 1, width: 1080,
                              height: 1920, codec: "avc1", hasAudio: false, identity: Data())))
        let file = ExportFileInfo(bytes: 32_500, seconds: 1, width: 1080, height: 1920,
                                  codec: "avc1", hasAudio: false, identity: movieID)
        try queue.complete(first.id, file: file)
        var recover: [UUID] = []
        let restored = try ExportQueueStore.restore(queue.archive(), interrupted: { recover.append($0.id) }) { _ in false }
        XCTAssertEqual(recover, [queue.jobs[1].id])
        XCTAssertTrue(restored.jobs.allSatisfy { $0.status == .interrupted })
        XCTAssertTrue(restored.jobs.allSatisfy { $0.result == nil })
        XCTAssertTrue(restored.jobs.allSatisfy { $0.sourceIdentity == sourceID })
    }

    func testExpiredHostReleasesAllPendingSlotsButPreservesCompletedResults() throws {
        var queue = try batch()
        let current = try XCTUnwrap(queue.beginNext())
        try queue.advance(current.id, to: .rendering)
        try queue.advance(current.id, to: .checking)
        let info = ExportFileInfo(bytes: 12345, seconds: 1, width: 1080, height: 1920,
                                  codec: "avc1", hasAudio: false, identity: movieID)
        try queue.complete(current.id, file: info)
        let next = try XCTUnwrap(queue.beginNext())
        try queue.enqueue(snapshot(), title: "Later", sourceIdentity: movieID, presets: [.original],
                          availableBytes: .max)
        try queue.stop(next.id, cancelled: true, reason: "Expired")
        queue.interruptWaiting()
        XCTAssertEqual(queue.jobs.map(\.status), [.completed, .cancelled, .interrupted])
        XCTAssertEqual(queue.jobs.first?.result, info)
        XCTAssertTrue(queue.paused)
        XCTAssertNil(queue.beginNext())
        XCTAssertEqual(queue.freeSlots, 6)
        let recovered = try ExportQueueStore.restore(queue.archive()) { $0.id == current.id }
        XCTAssertEqual(recovered.jobs, queue.jobs)
        XCTAssertTrue(recovered.paused)
    }

    func testHistoryLimitAlsoReservesLaunchSlotAndOnlyOneActiveJobIsClaimed() throws {
        var queue = ExportQueueStore()
        let captured = try snapshot()
        for i in 0..<11 {
            try queue.enqueue(captured, title: "Entry \(i)", sourceIdentity: sourceID, presets: [.original],
                              availableBytes: .max)
            let job = try XCTUnwrap(queue.beginNext())
            try queue.stop(job.id, cancelled: true, reason: nil)
        }
        let existing = queue.jobs
        XCTAssertEqual(queue.freeSlots, 1)
        XCTAssertThrowsError(try queue.enqueue(captured, title: "Extra", sourceIdentity: sourceID,
                                               presets: [.original], availableBytes: .max, reservingSlots: 1))
        XCTAssertEqual(queue.jobs, existing)
        try queue.retry(existing[0].id, availableBytes: .max, reservingSlots: 1)
        try queue.enqueue(captured, title: "Launch", sourceIdentity: sourceID, presets: [.original],
                          availableBytes: .max)
        XCTAssertEqual(queue.jobs.count, 12)
        XCTAssertThrowsError(try queue.retry(existing[1].id, availableBytes: .max, reservingSlots: 1))
        XCTAssertEqual(queue.freeSlots, 0)
        XCTAssertEqual(queue.beginNext()?.snapshot, captured)
        XCTAssertNil(queue.beginNext())
    }

    func testRejectsWrongClockDimensionsAndStaleResultsWithoutPublishing() throws {
        var queue = try batch()
        let first = try XCTUnwrap(queue.beginNext())
        try queue.advance(first.id, to: .rendering)
        try queue.advance(first.id, to: .checking)
        for (seconds, width, height) in [(0.01, 1080, 1920), (1.0, 1920, 1080), (Double.nan, 1080, 1920)] {
            let file = ExportFileInfo(bytes: 10, seconds: seconds, width: width,
                                      height: height, codec: "avc1", hasAudio: true, identity: movieID)
            XCTAssertThrowsError(try queue.complete(first.id, file: file))
            XCTAssertEqual(queue.jobs.first?.status, .checking)
            XCTAssertNil(queue.jobs.first?.result)
        }
        try queue.stop(first.id, cancelled: true, reason: nil)
        let stale = ExportFileInfo(bytes: 10, seconds: 1, width: 1080, height: 1920,
                                   codec: "avc1", hasAudio: true, identity: movieID)
        XCTAssertThrowsError(try queue.complete(first.id, file: stale))
        XCTAssertEqual(queue.jobs.first?.status, .cancelled)
    }
}
