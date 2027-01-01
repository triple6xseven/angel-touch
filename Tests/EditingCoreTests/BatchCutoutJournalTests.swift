// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class BatchCutoutJournalTests: XCTestCase {
    private func identity(_ char: String = "a", bytes: Int64 = 100) -> BatchCutoutFileIdentity {
        BatchCutoutFileIdentity(bytes: bytes, sha256: String(repeating: char, count: 64))!
    }
    private func input(_ journal: BatchCutoutJournal, index: Int, bytes: Int64 = 100,
                       width: Int = 100, height: Int = 80) -> BatchCutoutInputReceipt {
        .init(batchID: journal.id, itemID: journal.items[index].id, file: identity(bytes: bytes),
              upright: .init(width: width, height: height)!, color: .standardSRGB8)
    }
    private func result(_ journal: BatchCutoutJournal, input: BatchCutoutInputReceipt,
                        bytes: Int64 = 150, digest: String = "b") -> BatchCutoutResultReceipt {
        let foreground = PixelRect(x: 0, y: 0, width: 24, height: 16)
        let output = input.upright.expectedOutput(options: journal.options, foreground: foreground)!
        return .init(input: input, options: journal.options, file: identity(digest, bytes: bytes),
                     output: output, color: input.color, foreground: foreground,
                     transparentPixels: output.width * output.height - 384, nonzeroAlphaPixels: 384)
    }
    private func plain(_ count: Int) -> BatchCutoutJournal {
        .init(count: count, options: .init(style: .transparentPNG)!)!
    }

    func testImpossibleTransparentCoverageRejectedByCommitAndRecovery() throws {
        var journal = plain(1)
        let source = input(journal, index: 0, width: 2, height: 2)
        XCTAssertTrue(journal.admitVerifiedInput(source))
        let attempt = try XCTUnwrap(journal.begin(source.itemID))
        let before = journal
        let box = PixelRect(x: 0, y: 0, width: 1, height: 1)
        let impossible = BatchCutoutResultReceipt(input: source, options: journal.options, file: identity("b"),
            output: source.upright, color: source.color, foreground: box, transparentPixels: 2, nonzeroAlphaPixels: 2)
        // Previous predicate only counted the two classes against the output.
        XCTAssertEqual(impossible.transparentPixels + impossible.nonzeroAlphaPixels, 4)
        XCTAssertFalse(impossible.isValid)
        XCTAssertFalse(journal.commitVerifiedResult(impossible, attempt: attempt))
        XCTAssertEqual(journal, before)
        XCTAssertFalse(journal.recoverVerifiedResult(impossible))
        XCTAssertEqual(journal, before)
        let valid = BatchCutoutResultReceipt(input: source, options: journal.options, file: identity("b"),
            output: source.upright, color: source.color, foreground: box, transparentPixels: 3, nonzeroAlphaPixels: 1)
        XCTAssertTrue(journal.commitVerifiedResult(valid, attempt: attempt))
        XCTAssertEqual(BatchCutoutJournal.decodeBounded(try JSONEncoder().encode(journal)), journal)
        let sticker = try XCTUnwrap(BatchCutoutOptions(style: .sticker, radius: 1, margin: 1))
        let expanded = try XCTUnwrap(source.upright.expectedOutput(options: sticker, foreground: box))
        XCTAssertTrue(BatchCutoutResultReceipt(input: source, options: sticker, file: identity("b"),
            output: expanded, color: source.color, foreground: box, transparentPixels: expanded.width * expanded.height - 5, nonzeroAlphaPixels: 5).isValid)
    }

    func testFiftyUniqueReadyReceiptsRoundTripAndFiftyFirstRefused() throws {
        XCTAssertNil(BatchCutoutJournal(count: 51, options: .init(style: .transparentPNG)!))
        var journal = plain(50)
        for i in journal.items.indices {
            let source = input(journal, index: i)
            XCTAssertTrue(journal.admitVerifiedInput(source))
            let attempt = try XCTUnwrap(journal.begin(source.itemID))
            XCTAssertTrue(journal.commitVerifiedResult(result(journal, input: source), attempt: attempt))
        }
        XCTAssertEqual(journal.readyIDs.count, 50)
        XCTAssertEqual(Set(journal.readyIDs).count, 50)
        XCTAssertEqual(journal.completedCount, 50)
        let encoded = try JSONEncoder().encode(journal)
        XCTAssertLessThan(encoded.count, BatchCutoutJournal.maximumJournalBytes)
        XCTAssertEqual(BatchCutoutJournal.decodeBounded(encoded), journal)
    }

    func testVerifiedOrphanAdoptedWithoutSecondAttemptAndPendingCanResume() throws {
        var journal = plain(2)
        let a = input(journal, index: 0), b = input(journal, index: 1)
        XCTAssertTrue(journal.admitVerifiedInput(a)); XCTAssertTrue(journal.admitVerifiedInput(b))
        let token = try XCTUnwrap(journal.begin(a.itemID))
        XCTAssertNil(journal.begin(b.itemID)) // actor admission should serialize this
        let receipt = result(journal, input: a)
        let persistedBeforeJournal = try JSONEncoder().encode(journal)
        var restored = try XCTUnwrap(BatchCutoutJournal.decodeBounded(persistedBeforeJournal))
        // Platform supplies a *verified* complete atomic result directory.
        XCTAssertTrue(restored.recoverVerifiedResult(receipt))
        XCTAssertEqual(restored.readyIDs, [a.itemID])
        XCTAssertTrue(restored.recoverVerifiedResult(receipt)) // idempotent
        XCTAssertFalse(restored.commitVerifiedResult(receipt, attempt: token))
        XCTAssertNil(restored.begin(a.itemID))
        XCTAssertFalse(restored.recoverVerifiedResult(result(restored, input: a, digest: "c")))
        var beforeRename = try XCTUnwrap(BatchCutoutJournal.decodeBounded(persistedBeforeJournal))
        beforeRename.resumeInterrupted()
        let retry = try XCTUnwrap(beforeRename.begin(a.itemID))
        XCTAssertNotEqual(retry, token)
        XCTAssertFalse(beforeRename.commitVerifiedResult(receipt, attempt: token))
        XCTAssertTrue(beforeRename.commitVerifiedResult(receipt, attempt: retry))
        XCTAssertTrue(beforeRename.invalidateReady(a.itemID))
        XCTAssertTrue(beforeRename.readyIDs.isEmpty)
        XCTAssertEqual(beforeRename.items[0].failure, .corruptResult)
    }

    func testReceiptCannotChangeInputJobProfileOrUnshrinkGeometry() throws {
        var journal = plain(1)
        let source = input(journal, index: 0, width: 6000, height: 4000)
        XCTAssertTrue(source.isValid)
        XCTAssertTrue(journal.admitVerifiedInput(source))
        let token = try XCTUnwrap(journal.begin(source.itemID))
        let actual = result(journal, input: source)
        XCTAssertEqual(actual.output, source.upright)
        let resized = BatchCutoutResultReceipt(input: source, options: journal.options, file: identity("b"),
            output: .init(width: 4096, height: 2731)!, color: source.color, foreground: actual.foreground,
            transparentPixels: 1, nonzeroAlphaPixels: 1)
        XCTAssertFalse(resized.isValid)
        XCTAssertFalse(journal.commitVerifiedResult(resized, attempt: token))
        let wrongColor = BatchCutoutResultReceipt(input: source, options: journal.options, file: actual.file,
            output: actual.output, color: .embeddedRGB8(iccSHA256: identity("c").sha256), foreground: actual.foreground,
            transparentPixels: actual.transparentPixels, nonzeroAlphaPixels: actual.nonzeroAlphaPixels)
        XCTAssertFalse(journal.commitVerifiedResult(wrongColor, attempt: token))
        let stranger = BatchCutoutInputReceipt(batchID: UUID(), itemID: source.itemID, file: source.file, upright: source.upright, color: source.color)
        XCTAssertFalse(journal.commitVerifiedResult(result(journal, input: stranger), attempt: token))
        XCTAssertTrue(journal.commitVerifiedResult(actual, attempt: token))
    }

    func testStickerPreservesSubjectPixelScaleAndFullOuterPadding() throws {
        let options = try XCTUnwrap(BatchCutoutOptions(style: .sticker, radius: 4, margin: 6))
        var journal = try XCTUnwrap(BatchCutoutJournal(count: 1, options: options))
        let source = input(journal, index: 0)
        let receipt = result(journal, input: source)
        XCTAssertEqual(receipt.output.width, 44)
        XCTAssertEqual(receipt.output.height, 36)
        XCTAssertTrue(receipt.isValid)
        XCTAssertNil(BatchCutoutOptions(style: .sticker, radius: Int.max, margin: 2))
        XCTAssertNil(BatchCutoutGeometry(width: Int.max, height: Int.max))
        XCTAssertTrue(journal.admitVerifiedInput(source))
        let attempt = try XCTUnwrap(journal.begin(source.itemID))
        XCTAssertTrue(journal.pause(source.itemID, attempt: attempt))
        XCTAssertFalse(journal.commitVerifiedResult(receipt, attempt: attempt))
        XCTAssertNotNil(journal.begin(source.itemID))
    }

    func testOutputQuotaIsCheckedBeforePublishingAndRecoveryCannotBypassIt() throws {
        var journal = plain(9)
        for i in journal.items.indices {
            let item = input(journal, index: i)
            XCTAssertTrue(journal.admitVerifiedInput(item))
            let attempt = try XCTUnwrap(journal.begin(item.itemID))
            let receipt = result(journal, input: item, bytes: BatchCutoutJournal.maximumItemBytes)
            if i < 8 { XCTAssertTrue(journal.commitVerifiedResult(receipt, attempt: attempt)) }
            else {
                XCTAssertFalse(journal.commitVerifiedResult(receipt, attempt: attempt))
                XCTAssertFalse(journal.recoverVerifiedResult(receipt))
                XCTAssertTrue(journal.pause(item.itemID, attempt: attempt))
            }
        }
        XCTAssertEqual(journal.readyIDs.count, 8)
        XCTAssertEqual(journal.items.last?.phase, .staged)
        XCTAssertTrue(journal.isValid)
    }

    func testMixedFailuresAndCancellationKeepPreviouslyReadyResults() throws {
        var journal = plain(10)
        for i in 0..<4 {
            let item = input(journal, index: i)
            XCTAssertTrue(journal.admitVerifiedInput(item))
            let attempt = try XCTUnwrap(journal.begin(item.itemID))
            XCTAssertTrue(journal.commitVerifiedResult(result(journal, input: item), attempt: attempt))
        }
        let first = journal.items.prefix(4).map(\.result)
        for (i, failure) in [BatchCutoutJournal.Failure.providerUnavailable, .unsupportedSource, .noForeground, .invalidMask, .writeFailed].enumerated() {
            let item = input(journal, index: i + 4)
            XCTAssertTrue(journal.admitVerifiedInput(item))
            let attempt = try XCTUnwrap(journal.begin(item.itemID))
            XCTAssertTrue(journal.fail(item.itemID, attempt: attempt, reason: failure))
        }
        let pending = input(journal, index: 9)
        XCTAssertTrue(journal.admitVerifiedInput(pending))
        let canceled = try XCTUnwrap(journal.begin(pending.itemID))
        XCTAssertTrue(journal.pause(pending.itemID, attempt: canceled))
        XCTAssertFalse(journal.commitVerifiedResult(result(journal, input: pending), attempt: canceled))
        var restored = try XCTUnwrap(BatchCutoutJournal.decodeBounded(try JSONEncoder().encode(journal)))
        XCTAssertEqual(restored.readyIDs.count, 4)
        XCTAssertEqual(restored.completedCount, 9)
        let retry = try XCTUnwrap(restored.begin(pending.itemID))
        XCTAssertTrue(restored.commitVerifiedResult(result(restored, input: pending), attempt: retry))
        XCTAssertEqual(restored.readyIDs.count, 5)
        XCTAssertEqual(restored.completedCount, 10)
        XCTAssertEqual(restored.items.prefix(4).map(\.result), first)
        XCTAssertEqual(restored.items.filter { $0.phase == .failed }.count, 5)
    }
    func testQuotaMalformedJournalAndMixedFailureRemainBounded() throws {
        var journal = plain(10)
        for i in 0..<8 { XCTAssertTrue(journal.admitVerifiedInput(input(journal, index: i, bytes: BatchCutoutJournal.maximumItemBytes))) }
        XCTAssertFalse(journal.admitVerifiedInput(input(journal, index: 8)))
        XCTAssertTrue(journal.fail(journal.items[8].id, attempt: nil, reason: .unsupportedSource))
        XCTAssertTrue(journal.fail(journal.items[9].id, attempt: nil, reason: .providerUnavailable))
        XCTAssertEqual(journal.completedCount, 2)
        XCTAssertTrue(journal.readyIDs.isEmpty)
        let encoded = try JSONEncoder().encode(journal)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object["version"] = 2
        XCTAssertNil(BatchCutoutJournal.decodeBounded(try JSONSerialization.data(withJSONObject: object)))
        XCTAssertNil(BatchCutoutJournal.decodeBounded(Data(repeating: 0, count: BatchCutoutJournal.maximumJournalBytes + 1)))
        XCTAssertNil(BatchCutoutFileIdentity(bytes: 10, sha256: String(repeating: "z", count: 64)))
    }
}
