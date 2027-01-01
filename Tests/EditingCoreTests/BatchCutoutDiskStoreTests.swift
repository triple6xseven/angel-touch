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
}
