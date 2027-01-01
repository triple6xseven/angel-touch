// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

/// Portable storage witness. These are tiny authored PNG byte fixtures; the
/// injected verifier checks exact fixture bytes and independently known
/// metadata/digests, not Apple ImageIO or actual Vision model inference.
@MainActor
final class BatchCutoutDiskStoreTests: XCTestCase {
    private nonisolated static let source = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAAXNSR0IArs4c6QAAAA5JREFUeJxj+M/A8B8EARD4A/1OlcFvAAAAAElFTkSuQmCC")!
    private nonisolated static let result = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAAXNSR0IArs4c6QAAAA9JREFUeJxj+M/AAEQMDAAM/AH/XP0UlQAAAABJRU5ErkJggg==")!
    private nonisolated static let sourceHash = "f1796bdc1a47972d0a1355beca750b376c43520abc71e013015340fcc45430c1"
    private nonisolated static let resultHash = "3358a188ba80822c8e9960a78e43b2325e014ccdf8652bd9a41f67024608a2e8"
    private nonisolated static let verifier = BatchCutoutDiskVerifier(input: { url, receipt in
        try Data(contentsOf: url) == source && receipt.file.sha256 == sourceHash && receipt.upright.width == 2 && receipt.upright.height == 1
    }, result: { url, receipt in
        try Data(contentsOf: url) == result && receipt.file.sha256 == resultHash && receipt.output.width == 2 && receipt.output.height == 1 && receipt.transparentPixels == 1 && receipt.nonzeroAlphaPixels == 1
    })
    private nonisolated static func input(_ journal: BatchCutoutJournal, index: Int) -> BatchCutoutInputReceipt {
        .init(batchID: journal.id, itemID: journal.items[index].id,
              file: .init(bytes: Int64(source.count), sha256: sourceHash)!, upright: .init(width: 2, height: 1)!, color: .standardSRGB8)
    }
    private nonisolated static func receipt(_ input: BatchCutoutInputReceipt, options: BatchCutoutOptions) -> BatchCutoutResultReceipt {
        .init(input: input, options: options, file: .init(bytes: Int64(result.count), sha256: resultHash)!,
              output: .init(width: 2, height: 1)!, color: .standardSRGB8,
              foreground: .init(x: 0, y: 0, width: 1, height: 1), transparentPixels: 1, nonzeroAlphaPixels: 1)
    }
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("batch-disk-test-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
    private func makeStore(_ root: URL, count: Int) throws -> BatchCutoutDiskStore {
        try BatchCutoutDiskStore.create(root: root.appendingPathComponent("jobs"), count: count,
                                       options: .init(style: .transparentPNG)!, verifier: Self.verifier)
    }
    private func pair<T: Encodable>(_ dir: URL, file: String, data: Data, receipt: T) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try data.write(to: dir.appendingPathComponent(file))
        try JSONEncoder().encode(receipt).write(to: dir.appendingPathComponent("receipt.json"), options: .atomic)
    }
    private func reopen(_ root: URL, id: UUID) async throws -> BatchCutoutDiskStore {
        try await BatchCutoutDiskStore.open(root: root.appendingPathComponent("jobs"), batchID: id, verifier: Self.verifier)
    }

    func testFiftyRealDiskTransactionsAndExactFixtureBytesAfterReopen() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 50)
        let batch = await store.snapshot()
        for index in batch.items.indices {
            let input = Self.input(batch, index: index)
            try await store.stage(source: provider, receipt: input)
            let published = try await store.render(input.itemID) { source, destination, input, options, budget in
                guard try Data(contentsOf: source) == Self.source else { throw BatchCutoutDiskIssue.invalidReceipt }
                guard budget >= Int64(Self.result.count) else { throw BatchCutoutDiskIssue.quotaExceeded }
                try Self.result.write(to: destination)
                return Self.receipt(input, options: options)
            }
            XCTAssertEqual(published.receipt.input, input)
            XCTAssertEqual(try Data(contentsOf: published.url), Self.result)
        }
        let reopened = try await reopen(root, id: batch.id)
        let files = try await reopened.publicFiles(), state = await reopened.snapshot()
        XCTAssertEqual(files.count, 50); XCTAssertEqual(Set(files.values).count, 50)
        XCTAssertEqual(state.readyIDs.count, 50)
        for url in files.values { XCTAssertEqual(try Data(contentsOf: url), Self.result) }
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testConstructedCrashStatesPendingOrphanAndReadyDoNotDuplicateResults() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 2)
        var batch = await store.snapshot()
        let a = Self.input(batch, index: 0), b = Self.input(batch, index: 1)
        let folder = store.folder
        // A: complete staged input orphan, plus a partial result pending dir.
        try pair(folder.appendingPathComponent(a.itemID.uuidString + ".input"), file: "source.bin", data: Self.source, receipt: a)
        let pending = folder.appendingPathComponent(a.itemID.uuidString + ".result.pending-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        try Self.result.write(to: pending.appendingPathComponent("result.png"))
        // B: the second item has a rendering journal but a complete final pair.
        try pair(folder.appendingPathComponent(b.itemID.uuidString + ".input"), file: "source.bin", data: Self.source, receipt: b)
        XCTAssertTrue(batch.admitVerifiedInput(b)); XCTAssertNotNil(batch.begin(b.itemID))
        try JSONEncoder().encode(batch).write(to: folder.appendingPathComponent("journal.json"), options: .atomic)
        let final = folder.appendingPathComponent(b.itemID.uuidString + ".result")
        try pair(final, file: "result.png", data: Self.result, receipt: Self.receipt(b, options: batch.options))
        let reopened = try await reopen(root, id: batch.id)
        let recovered = await reopened.snapshot()
        XCTAssertEqual(recovered.items[0].phase, .staged)
        XCTAssertEqual(recovered.readyIDs, [b.itemID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        let again = try await reopen(root, id: batch.id)
        let againState = await again.snapshot(), files = try await again.publicFiles()
        XCTAssertEqual(againState, recovered)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try Data(contentsOf: files[b.itemID]!), Self.result)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testCorruptReadyAndSymlinkOrphanNeverPublishedOrDeleteTarget() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 2)
        let batch = await store.snapshot()
        for index in 0..<2 { try await store.stage(source: provider, receipt: Self.input(batch, index: index)) }
        let a = Self.input(batch, index: 0), b = Self.input(batch, index: 1)
        try await store.render(a.itemID) { _, destination, input, options, budget in
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        let folder = store.folder
        try Data(repeating: 0, count: Self.result.count).write(to: folder.appendingPathComponent(a.itemID.uuidString + ".result/result.png"))
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try pair(outside, file: "result.png", data: Self.result, receipt: Self.receipt(b, options: batch.options))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(b.itemID.uuidString + ".result"), withDestinationURL: outside)
        let reopened = try await reopen(root, id: batch.id)
        let state = await reopened.snapshot(), files = try await reopened.publicFiles()
        XCTAssertTrue(files.isEmpty)
        XCTAssertEqual(state.items.map(\.failure), [.corruptResult, .corruptResult])
        XCTAssertEqual(try Data(contentsOf: outside.appendingPathComponent("result.png")), Self.result)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(b.itemID.uuidString + ".result").path))
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testLiveCatalogNeverMarksAnAwaitingPickerProviderAsLost() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 2)
        let initial = await store.snapshot()
        let first = Self.input(initial, index: 0), second = Self.input(initial, index: 1)
        try await store.stage(source: provider, receipt: first)
        _ = try await store.publicFiles()
        let queried = await store.snapshot()
        XCTAssertEqual(queried.items[1].phase, .awaitingSource)
        XCTAssertNil(queried.items[1].failure)
        try await store.stage(source: provider, receipt: second)
        let staged = await store.snapshot()
        XCTAssertEqual(staged.items.map(\.phase), [.staged, .staged])
    }
    func testPhysicalOrphanBytesCountAgainstOutputQuotaBeforeRunningRenderer() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 9)
        let batch = await store.snapshot(), item = Self.input(batch, index: 8)
        try await store.stage(source: provider, receipt: item)
        // Sparse files count by logical size, conservatively, without writing
        // 512 MiB of data. They are not verified or journal-ready results.
        for i in 0..<8 {
            let orphan = store.folder.appendingPathComponent(batch.items[i].id.uuidString + ".result")
            try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
            let payload = orphan.appendingPathComponent("result.png")
            XCTAssertTrue(FileManager.default.createFile(atPath: payload.path, contents: nil))
            let handle = try FileHandle(forWritingTo: payload)
            try handle.truncate(atOffset: UInt64(BatchCutoutJournal.maximumItemBytes)); try handle.close()
        }
        do {
            try await store.render(item.itemID) { _,_,_,_,_ in throw BatchCutoutDiskIssue.invalidReceipt }
            XCTFail("logical orphan output quota was ignored")
        } catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .quotaExceeded) }
        let state = await store.snapshot()
        XCTAssertEqual(state.items.last?.phase, .staged)
        XCTAssertTrue(state.readyIDs.isEmpty)
        try await store.recordOutputLimit(item.itemID)
        let limited = await store.snapshot()
        XCTAssertEqual(limited.items.last?.phase, .failed)
        XCTAssertEqual(limited.items.last?.failure, .outputLimit)
    }

    func testPositiveRemainingOutputQuotaRefusalDoesNotBlockSmallerNextResult() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 12)
        let batch = await store.snapshot()
        let mib: Int64 = 1024 * 1024
        // Sparse orphan payloads model 480 MiB of owned physical output
        // without allocating hundreds of MiB or claiming verified PNGs.
        for i in 0..<8 {
            let orphan = store.folder.appendingPathComponent(batch.items[i].id.uuidString + ".result")
            try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
            let payload = orphan.appendingPathComponent("result.png")
            XCTAssertTrue(FileManager.default.createFile(atPath: payload.path, contents: nil))
            let handle = try FileHandle(forWritingTo: payload)
            try handle.truncate(atOffset: UInt64(60 * mib)); try handle.close()
        }
        let first = Self.input(batch, index: 8), oversized = Self.input(batch, index: 9)
        let small = Self.input(batch, index: 10), ioFailure = Self.input(batch, index: 11)
        for input in [first, oversized, small, ioFailure] { try await store.stage(source: provider, receipt: input) }
        let firstResult = try await store.render(first.itemID) { _, destination, input, options, _ in
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        do {
            try await store.render(oversized.itemID) { _, destination, _, _, budget in
                guard budget == 32 * mib - Int64(Self.result.count), budget < 40 * mib else {
                    throw BatchCutoutDiskIssue.invalidReceipt
                }
                // A bounded sink may have written a prefix before refusing
                // the next chunk. The prefix must not become a final pair.
                try Self.result.prefix(16).write(to: destination)
                throw BatchCutoutDiskIssue.quotaExceeded
            }
            XCTFail("oversized encoded output was accepted")
        } catch {
            XCTAssertEqual(error as? BatchCutoutDiskIssue, .quotaExceeded)
        }
        let refused = await store.snapshot()
        XCTAssertEqual(refused.items[9].phase, .failed)
        XCTAssertEqual(refused.items[9].failure, .outputLimit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.appendingPathComponent(oversized.itemID.uuidString + ".result").path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
        XCTAssertFalse(entries.contains { $0.hasPrefix(oversized.itemID.uuidString + ".result.pending-") })
        let secondResult = try await store.render(small.itemID) { _, destination, input, options, budget in
            guard budget == 32 * mib - Int64(Self.result.count) else { throw BatchCutoutDiskIssue.invalidReceipt }
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        do {
            try await store.render(ioFailure.itemID) { _, _, _, _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
            XCTFail("I/O failure was accepted")
        } catch { XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace) }
        let state = await store.snapshot(), files = try await store.publicFiles()
        XCTAssertEqual(state.readyIDs, [first.itemID, small.itemID])
        XCTAssertEqual(state.items[9].failure, .outputLimit)
        XCTAssertEqual(state.items[11].failure, .writeFailed)
        XCTAssertEqual(Set(files.keys), Set([first.itemID, small.itemID]))
        XCTAssertEqual(try Data(contentsOf: firstResult.url), Self.result)
        XCTAssertEqual(try Data(contentsOf: secondResult.url), Self.result)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
        let restored = try await reopen(root, id: batch.id)
        let restoredState = await restored.snapshot(), restoredFiles = try await restored.publicFiles()
        XCTAssertEqual(restoredState.items[9].failure, .outputLimit)
        XCTAssertEqual(Set(restoredFiles.keys), Set([first.itemID, small.itemID]))
        let shareRoot = root.appendingPathComponent("share")
        do {
            _ = try await restored.prepareShare(ids: [first.itemID, oversized.itemID], root: shareRoot)
            XCTFail("capacity-refused item was accepted for sharing")
        } catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .invalidReceipt) }
        let lease = try await restored.prepareShare(ids: [first.itemID, small.itemID], root: shareRoot)
        XCTAssertEqual(lease.files.count, 2)
        for file in lease.files { XCTAssertEqual(try Data(contentsOf: file), Self.result) }
    }

    private actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var started = false
        func suspend() async { started = true; await withCheckedContinuation { continuation = $0 } }
        func waitUntilStarted() async { while !started { await Task.yield() } }
        func release() { continuation?.resume(); continuation = nil }
    }
    func testInFlightCancellationDrainsBeforeSecondRenderAndDoesNotPublishLateResult() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 2)
        let batch = await store.snapshot(), gate = Gate()
        let a = Self.input(batch, index: 0), b = Self.input(batch, index: 1)
        try await store.stage(source: provider, receipt: a); try await store.stage(source: provider, receipt: b)
        let worker = Task {
            try await store.render(a.itemID) { _, destination, input, options, budget in
                await gate.suspend()
                // A late renderer returns a valid file even after cancel.
                try Self.result.write(to: destination); return Self.receipt(input, options: options)
            }
        }
        await gate.waitUntilStarted()
        do {
            try await store.render(b.itemID) { _,_,_,_,_ in throw BatchCutoutDiskIssue.invalidReceipt }
            XCTFail("second render was admitted while first awaited")
        } catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .busy) }
        worker.cancel(); await gate.release()
        do { try await worker.value; XCTFail("late canceled result was published") }
        catch { XCTAssertTrue(error is CancellationError) }
        let paused = await store.snapshot(), files = try await store.publicFiles()
        XCTAssertEqual(paused.items.map(\.phase), [.staged, .staged]); XCTAssertTrue(files.isEmpty)
        try await store.render(a.itemID) { _, destination, input, options, budget in
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        let resumed = try await store.publicFiles()
        XCTAssertEqual(resumed.count, 1)
    }
    func testLiveRecoveryAdoptsCommittedInputWithoutLosingOtherProvider() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 3)
        let batch = await store.snapshot()
        let a = Self.input(batch, index: 0), b = Self.input(batch, index: 1), c = Self.input(batch, index: 2)
        try pair(store.folder.appendingPathComponent(a.itemID.uuidString + ".input"), file: "source.bin", data: Self.source, receipt: a)
        try await store.reconcileLive(preservingAwaiting: [b.itemID, c.itemID])
        let recovered = await store.snapshot()
        XCTAssertEqual(recovered.items.map(\.phase), [.staged,.awaitingSource,.awaitingSource])
        try await store.stage(source: provider, receipt: b)
        let reopened = try await reopen(root, id: batch.id)
        let restored = await reopened.snapshot()
        XCTAssertEqual(restored.items.map(\.phase), [.staged,.staged,.failed])
        XCTAssertEqual(restored.items.last?.failure, .providerUnavailable)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testProviderFailureAdoptsValidOrphanAndPersistsMissingFailure() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(root, count: 2)
        let batch = await store.snapshot()
        let a = Self.input(batch, index: 0), b = Self.input(batch, index: 1)
        try pair(store.folder.appendingPathComponent(a.itemID.uuidString + ".input"), file: "source.bin", data: Self.source, receipt: a)
        let recovered = try await store.recordProviderFailure(a.itemID, reason: .providerUnavailable)
        XCTAssertEqual(recovered, .staged)
        let failed = try await store.recordProviderFailure(b.itemID, reason: .unsupportedSource)
        XCTAssertEqual(failed, .failed)
        let reopened = try await reopen(root, id: batch.id)
        let state = await reopened.snapshot()
        XCTAssertEqual(state.items.map(\.phase), [.staged,.failed])
        XCTAssertEqual(state.items[1].failure, .unsupportedSource)
    }

    func testDiscoveryAndClearOwnedBatchNeverDeleteProvider() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let jobs = root.appendingPathComponent("jobs")
        XCTAssertEqual(try BatchCutoutDiskStore.discover(root: jobs), [])
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 1)
        let batch = await store.snapshot()
        XCTAssertEqual(try BatchCutoutDiskStore.discover(root: jobs), [batch.id])
        try await store.stage(source: provider, receipt: Self.input(batch, index: 0))
        let unexpected = store.folder.appendingPathComponent("unexpected")
        try FileManager.default.createSymbolicLink(at: unexpected, withDestinationURL: provider)
        do { try await store.discardOwnedBatch(); XCTFail("unexpected link accepted") }
        catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .unsafePath) }
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
        try FileManager.default.removeItem(at: unexpected)
        try await store.discardOwnedBatch()
        XCTAssertEqual(try BatchCutoutDiskStore.discover(root: jobs), [])
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testNoncanonicalPendingNamesNeverConferOwnership() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 1)
        let batch = await store.snapshot(), id = batch.items[0].id.uuidString
        try await store.stage(source: provider, receipt: Self.input(batch, index: 0))
        let suffix = ".result.pending-" + UUID().uuidString
        let canonical = store.folder.appendingPathComponent(id + suffix)
        let unrelated = store.folder.appendingPathComponent(id + "." + suffix)
        for folder in [canonical, unrelated] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("marker".utf8).write(to: folder.appendingPathComponent("result.png"))
            // A process may have stopped while writing this private receipt.
            try Data().write(to: folder.appendingPathComponent("receipt.json"))
        }
        try await store.reconcileLive(preservingAwaiting: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonical.path))
        XCTAssertEqual(try Data(contentsOf: unrelated.appendingPathComponent("result.png")), Data("marker".utf8))
        do { try await store.discardOwnedBatch(); XCTFail("noncanonical folder accepted") }
        catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .unsafePath) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testShareLeaseUniqueOrderedNamesAndAllOrNothingVerification() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let provider = root.appendingPathComponent("original.png"); try Self.source.write(to: provider)
        let store = try makeStore(root, count: 2), shareRoot = root.appendingPathComponent("share")
        let batch = await store.snapshot()
        for index in batch.items.indices {
            let input = Self.input(batch, index: index)
            try await store.stage(source: provider, receipt: input)
            try await store.render(input.itemID) { _, destination, input, options, _ in
                try Self.result.write(to: destination); return Self.receipt(input, options: options)
            }
        }
        var lease: BatchCutoutShareLease? = try await store.prepareShare(ids: Array(batch.items.map(\.id).reversed()), root: shareRoot)
        let files = try XCTUnwrap(lease?.files)
        XCTAssertEqual(files.count, 2)
        XCTAssertEqual(Set(files.map(\.lastPathComponent)).count, 2)
        XCTAssertTrue(files[0].lastPathComponent.contains(batch.items[0].id.uuidString))
        XCTAssertTrue(files[1].lastPathComponent.contains(batch.items[1].id.uuidString))
        XCTAssertTrue(files.allSatisfy { $0.pathExtension == "png" && (try? Data(contentsOf: $0)) == Self.result })
        do { _ = try await store.prepareShare(ids: batch.items.map(\.id), root: shareRoot); XCTFail("second live lease admitted") }
        catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .busy) }
        do { try await store.discardOwnedBatch(); XCTFail("clear admitted while sharing") }
        catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .busy) }
        lease = nil
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: shareRoot.path).isEmpty)
        let output = store.folder.appendingPathComponent(batch.items[1].id.uuidString + ".result/result.png")
        try Data(repeating: 0,count: Self.result.count).write(to: output)
        do { _ = try await store.prepareShare(ids: batch.items.map(\.id), root: shareRoot); XCTFail("corrupt result shared") }
        catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .invalidReceipt) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: shareRoot.path).isEmpty)
        let after = await store.snapshot()
        XCTAssertEqual(after.items[1].failure, .corruptResult)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

    func testShareRejectsReplacementAfterVerifiedCopyAndPreservesBothTrees() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = root.appendingPathComponent("original.png")
        let shareRoot = root.appendingPathComponent("share")
        let moved = root.appendingPathComponent("moved-share")
        let foreign = Data(repeating: 0x5a, count: Self.result.count)
        try Self.source.write(to: provider)
        let verifying = BatchCutoutDiskVerifier(input: Self.verifier.input, result: { url, receipt in
            guard try Self.verifier.result(url, receipt) else { return false }
            let directory = url.deletingLastPathComponent()
            if directory.deletingLastPathComponent().path == shareRoot.path {
                // A deterministic ordinary move at the final per-file
                // verification boundary, not a timing-dependent race.
                try FileManager.default.moveItem(at: directory, to: moved)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                try foreign.write(to: url)
            }
            return true
        })
        let store = try BatchCutoutDiskStore.create(root: root.appendingPathComponent("jobs"), count: 1,
                           options: .init(style: .transparentPNG)!, verifier: verifying)
        let batch = await store.snapshot()
        let input = Self.input(batch, index: 0)
        try await store.stage(source: provider, receipt: input)
        let output = try await store.render(input.itemID) { _, destination, input, options, _ in
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        let expected = await store.snapshot()
        do {
            let lease = try await store.prepareShare(ids: [input.itemID], root: shareRoot)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(lease.files.first)), foreign)
            XCTFail("Replacement share tree was published")
        } catch { XCTAssertEqual(error as? BatchCutoutDiskIssue, .unsafePath) }
        let folder = try XCTUnwrap(fm.contentsOfDirectory(at: shareRoot, includingPropertiesForKeys: nil).first)
        let file = "Angel-Cutout-01-" + input.itemID.uuidString + ".png"
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(file)), foreign)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(file)), Self.result)
        XCTAssertEqual(try Data(contentsOf: output.url), Self.result)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
        let after = await store.snapshot()
        XCTAssertEqual(after, expected)
    }

    func testShareReleasePreservesReplacementAfterRootMove() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let provider = root.appendingPathComponent("original.png")
        let shareRoot = root.appendingPathComponent("share")
        let moved = root.appendingPathComponent("former-share")
        let foreign = Data(repeating: 0x5a, count: Self.result.count)
        try Self.source.write(to: provider)
        let store = try makeStore(root, count: 1), batch = await store.snapshot()
        let input = Self.input(batch, index: 0)
        try await store.stage(source: provider, receipt: input)
        let output = try await store.render(input.itemID) { _, destination, input, options, _ in
            try Self.result.write(to: destination); return Self.receipt(input, options: options)
        }
        let expected = await store.snapshot()
        var lease: BatchCutoutShareLease? = try await store.prepareShare(ids: [input.itemID], root: shareRoot)
        let url = try XCTUnwrap(lease?.files.first)
        let child = url.deletingLastPathComponent().lastPathComponent
        try fm.moveItem(at: shareRoot, to: moved)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try foreign.write(to: url)
        lease = nil
        XCTAssertEqual(try Data(contentsOf: url), foreign)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(child).appendingPathComponent(url.lastPathComponent)), Self.result)
        XCTAssertEqual(try Data(contentsOf: output.url), Self.result)
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
        let after = await store.snapshot()
        XCTAssertEqual(after, expected)
    }

    func testInterruptedUncommittedCreateDoesNotBlockCommittedBatchDiscovery() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(root, count: 1), jobs = root.appendingPathComponent("jobs")
        let committed = await store.snapshot()
        let journal = try XCTUnwrap(BatchCutoutJournal(count: 2, options: .init(style: .transparentPNG)!))
        let pending = jobs.appendingPathComponent(journal.id.uuidString + ".pending-create")
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        try JSONEncoder().encode(journal).write(to: pending.appendingPathComponent("journal.json"))
        let oldEmpty = jobs.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: oldEmpty, withIntermediateDirectories: false)
        let partial = jobs.appendingPathComponent(UUID().uuidString + ".pending-create")
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: false)
        try Data([0x7b]).write(to: partial.appendingPathComponent("journal.json"))
        XCTAssertEqual(try BatchCutoutDiskStore.discover(root: jobs), [committed.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pending.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldEmpty.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        let unexpected = jobs.appendingPathComponent(UUID().uuidString + ".pending-create")
        try FileManager.default.createDirectory(at: unexpected, withIntermediateDirectories: false)
        try Data([1]).write(to: unexpected.appendingPathComponent("unknown"))
        XCTAssertThrowsError(try BatchCutoutDiskStore.discover(root: jobs))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unexpected.appendingPathComponent("unknown").path))
    }

    func testRecentAbandonedShareRetainedAndLaterOwnedCleanup() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let shareRoot = root.appendingPathComponent("share")
        let prior = shareRoot.appendingPathComponent("share-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: prior, withIntermediateDirectories: true)
        let file = prior.appendingPathComponent("Angel-Cutout-01-" + UUID().uuidString + ".png")
        try Self.result.write(to: file)
        let now = Date()
        try BatchCutoutDiskStore.clearAbandonedShareLeases(root: shareRoot, now: now)
        XCTAssertEqual(try Data(contentsOf: file), Self.result)
        try BatchCutoutDiskStore.clearAbandonedShareLeases(root: shareRoot, now: now.addingTimeInterval(48*3600))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testInterruptedJournalWriteKeepsCommittedJournalAndCleansKnownScratch() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(root, count: 1)
        let state = await store.snapshot()
        let provider = root.appendingPathComponent("source.png"); try Self.source.write(to: provider)
        let input = Self.input(state, index: 0)
        try pair(store.folder.appendingPathComponent(input.itemID.uuidString + ".input"), file: "source.bin", data: Self.source, receipt: input)
        let partial = store.folder.appendingPathComponent("journal.pending-" + UUID().uuidString)
        try Data([0x7b]).write(to: partial)
        let restored = try await reopen(root, id: state.id)
        let recovered = await restored.snapshot()
        XCTAssertEqual(recovered.items[0].phase, .staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertEqual(try Data(contentsOf: provider), Self.source)
    }

}
