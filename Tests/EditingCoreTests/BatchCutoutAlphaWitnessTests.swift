// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class BatchCutoutAlphaWitnessTests: XCTestCase {
    private func receipt(_ journal: BatchCutoutJournal, input: BatchCutoutInputReceipt, box: PixelRect,
                         occupied: Int) throws -> BatchCutoutResultReceipt {
        let output = try XCTUnwrap(input.upright.expectedOutput(options: journal.options, foreground: box))
        let identity = try XCTUnwrap(BatchCutoutFileIdentity(bytes: 90, sha256: String(repeating: "b", count: 64)))
        return .init(input: input, options: journal.options, file: identity, output: output, color: input.color,
                     foreground: box, transparentPixels: output.width * output.height - occupied, nonzeroAlphaPixels: occupied)
    }

    private func fixture(_ options: BatchCutoutOptions, width: Int, height: Int) throws -> (BatchCutoutJournal, BatchCutoutInputReceipt) {
        var journal = try XCTUnwrap(BatchCutoutJournal(count: 1, options: options))
        let identity = try XCTUnwrap(BatchCutoutFileIdentity(bytes: 100, sha256: String(repeating: "a", count: 64)))
        let source = BatchCutoutInputReceipt(batchID: journal.id, itemID: journal.items[0].id, file: identity,
            upright: try XCTUnwrap(BatchCutoutGeometry(width: width, height: height)), color: .standardSRGB8)
        XCTAssertTrue(journal.admitVerifiedInput(source))
        return (journal, source)
    }

    func testImpossibleSupportAndStickerMarginRefusedBeforePublication() throws {
        let plain = try XCTUnwrap(BatchCutoutOptions(style: .transparentPNG))
        let sticker = try XCTUnwrap(BatchCutoutOptions(style: .sticker, radius: 1, margin: 1))
        for options in [plain, sticker] {
            let (initial, source) = try fixture(options, width: 3, height: 3)
            var journal = initial
            let attempt = try XCTUnwrap(journal.begin(source.itemID))
            let before = journal
            let box = PixelRect(x: 0, y: 1, width: 2, height: 1)
            // Single occupied pixel cannot span two columns; a 6×5 sticker
            // cannot have >4×3 occupied pixels and preserve a 1px clear frame.
            let badCount = options.style == .transparentPNG ? 1 : 13
            let impossible = try receipt(journal, input: source, box: box, occupied: badCount)
            XCTAssertFalse(impossible.isValid)
            XCTAssertFalse(journal.commitVerifiedResult(impossible, attempt: attempt))
            var recovered = before
            XCTAssertFalse(recovered.recoverVerifiedResult(impossible))
            XCTAssertEqual(recovered, before)
            XCTAssertEqual(journal, before)
            let control = try receipt(journal, input: source, box: box, occupied: options.style == .transparentPNG ? 2 : 8)
            XCTAssertTrue(journal.commitVerifiedResult(control, attempt: attempt))
            XCTAssertEqual(BatchCutoutJournal.decodeBounded(try JSONEncoder().encode(journal)), journal)
        }
    }

    private func summary(_ geometry: BatchCutoutGeometry, points: [(Int,Int)], bandRows: Int) throws -> BatchCutoutAlphaSummary {
        var witness = try XCTUnwrap(BatchCutoutAlphaWitness(geometry: geometry))
        for row in stride(from: 0, to: geometry.height, by: bandRows) {
            let count = min(bandRows, geometry.height - row)
            var bytes = [UInt8](repeating: 0, count: geometry.width*count*4)
            for (x,y) in points where row <= y && y < row+count { bytes[((y-row)*geometry.width+x)*4+3] = 1 }
            XCTAssertTrue(try bytes.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: row, rowCount: count) })
        }
        return try XCTUnwrap(witness.finish())
    }

    func testSameCountShiftedTransparentSupportRefusedAcrossBands() throws {
        let plain = try XCTUnwrap(BatchCutoutOptions(style: .transparentPNG))
        let (journal, source) = try fixture(plain, width: 7, height: 70)
        let expected = try receipt(journal, input: source, box: .init(x: 1, y: 2, width: 5, height: 67), occupied: 2)
        let real = try summary(source.upright, points: [(1,2),(5,68)], bandRows: 64)
        XCTAssertTrue(real.matches(expected))
        XCTAssertEqual(real, try summary(source.upright, points: [(1,2),(5,68)], bandRows: 1))
        let moved = try summary(source.upright, points: [(2,2),(6,68)], bandRows: 63)
        XCTAssertEqual(moved.nonzero, real.nonzero); XCTAssertEqual(moved.transparent, real.transparent)
        XCTAssertFalse(moved.matches(expected))
        let flipped = try summary(source.upright, points: [(1,67),(5,1)], bandRows: 64)
        XCTAssertFalse(flipped.matches(expected))
    }

    func testStickerMustRetainPaddedSupportAndEntireClearFrame() throws {
        let sticker = try XCTUnwrap(BatchCutoutOptions(style: .sticker, radius: 1, margin: 2))
        let (journal, source) = try fixture(sticker, width: 4, height: 4)
        let expected = try receipt(journal, input: source, box: .init(x: 1, y: 1, width: 2, height: 2), occupied: 6)
        let good = try summary(expected.output, points: [(2,3),(3,3),(4,3),(3,4),(4,4),(5,4)], bandRows: 3)
        XCTAssertTrue(good.matches(expected))
        let outside = try summary(expected.output, points: [(1,3),(3,3),(4,3),(3,4),(4,4),(5,4)], bandRows: 3)
        XCTAssertEqual(outside.nonzero, good.nonzero); XCTAssertFalse(outside.matches(expected))
        let shifted = try summary(expected.output, points: [(2,2),(3,2),(4,2),(2,3),(3,3),(4,3)], bandRows: 3)
        XCTAssertEqual(shifted.nonzero, good.nonzero); XCTAssertFalse(shifted.matches(expected))
    }

    func testMalformedBandsAndIncompleteReadbackDoNotAdvance() throws {
        let geometry = try XCTUnwrap(BatchCutoutGeometry(width: 2, height: 65))
        var witness = try XCTUnwrap(BatchCutoutAlphaWitness(geometry: geometry))
        let two = [UInt8](repeating: 0, count: 16)
        XCTAssertFalse(try two.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 1, rowCount: 2) })
        XCTAssertFalse(try two.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 1) })
        XCTAssertFalse(try two.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 65) })
        XCTAssertTrue(try two.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 2) })
        XCTAssertNil(witness.finish())
        XCTAssertFalse(try two.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 2) })
        let rest = [UInt8](repeating: 0, count: 63*8)
        XCTAssertTrue(try rest.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 2, rowCount: 63) })
        let complete = try XCTUnwrap(witness.finish())
        XCTAssertEqual(complete.transparent, 130); XCTAssertEqual(complete.nonzero, 0); XCTAssertNil(complete.bounds)
    }

    func testPrecancelledBandLeavesWitnessReusable() async throws {
        let geometry = try XCTUnwrap(BatchCutoutGeometry(width: 2, height: 1))
        let task = Task.detached { () throws -> BatchCutoutAlphaWitness in
            guard var witness = BatchCutoutAlphaWitness(geometry: geometry) else { throw CancellationError() }
            withUnsafeCurrentTask { $0?.cancel() }
            let pixels: [UInt8] = [0,0,0,1, 0,0,0,0]
            do {
                _ = try pixels.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 1) }
                throw NSError(domain: "BatchCutoutAlphaWitnessTests", code: 1)
            } catch is CancellationError {
                return witness
            }
        }
        var witness = try await task.value
        XCTAssertNil(witness.finish())
        let pixels: [UInt8] = [0,0,0,1, 0,0,0,0]
        XCTAssertTrue(try pixels.withUnsafeBufferPointer { try witness.appendRGBA($0, startRow: 0, rowCount: 1) })
        XCTAssertEqual(witness.finish()?.bounds, PixelRect(x: 0, y: 0, width: 1, height: 1))
    }

}
