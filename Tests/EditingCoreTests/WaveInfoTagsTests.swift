// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class WaveInfoTagsTests: XCTestCase {
    private func pair() throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return (folder.appendingPathComponent("source.wav"), folder.appendingPathComponent("copy.wav"))
    }

    private func little<T: FixedWidthInteger>(_ x: T) -> Data {
        withUnsafeBytes(of: x.littleEndian) { Data($0) }
    }

    private func chunk(_ name: String, _ payload: Data, pad: UInt8 = 0) -> Data {
        var result = Data(name.utf8)
        result += little(UInt32(payload.count))
        result += payload
        if payload.count % 2 == 1 { result.append(pad) }
        return result
    }

    private func wave(_ body: Data) -> Data { chunk("RIFF", Data("WAVE".utf8) + body) }
    private func info(_ tags: Data) -> Data { chunk("LIST", Data("INFO".utf8) + tags) }
    private func tag(_ key: String, _ text: String) -> Data { chunk(key, Data(text.utf8) + Data([0])) }

    // One 48 kHz channel of integer PCM. Three frames and an odd-byte pad.
    private var pcm: Data { chunk("fmt ", Data([1,0,1,0,128,187,0,0,128,187,0,0,1,0,8,0])) }
    private var audio: Data { chunk("data", Data([127,248,129])) }

    func testSevenFieldsAndOddPaddingPreserveOtherChunksAndSource() throws {
        let (original, copy) = try pair()
        let other = chunk("bext", Data([0,5,11,0,17,0]))
        let cue = chunk("LIST", Data("adtl".utf8) + chunk("labl", Data([1,0,0,0,87,0])))
        let source = pcm + other + audio + cue
        try wave(source).write(to: original)
        let fields = MediaTagFields(title: "Сцена 5", artist: "Renée", album: "Album", genre: "FX",
                                    date: "2026-12-29", comment: "Quiet", copyright: "© Studio")
        XCTAssertEqual(try WaveInfoTags.read(from: original), MediaTagFields())
        try WaveInfoTags.copy(from: original, to: copy, applying: fields)
        var tags = tag("INAM", fields.title) + tag("IART", fields.artist)
        tags += tag("IPRD", fields.album) + tag("IGNR", fields.genre)
        tags += tag("ICRD", fields.date) + tag("ICMT", fields.comment) + tag("ICOP", fields.copyright)
        XCTAssertEqual(try Data(contentsOf: original), wave(source))
        XCTAssertEqual(try Data(contentsOf: copy), wave(source + info(tags)))
        XCTAssertEqual(try WaveInfoTags.read(from: copy), fields)
    }

    func testReplaceInteriorListClearsStaleTextKeepsOpaqueTagsAndStableAudioOffset() throws {
        let (original, copy) = try pair()
        let opaque = chunk("ISFT", Data([0xff,0x21,0x84]), pad: 0x5a)
        let unchanged = chunk("IPRD", Data("Untouched".utf8))
        let old = info(tag("ICOP", "Remove me") + opaque + unchanged + tag("INAM", "Old"))
        let source = wave(pcm + old + audio)
        try source.write(to: original)
        let next = MediaTagFields(title: "A", album: "Untouched")
        try WaveInfoTags.copy(from: original, to: copy, applying: next)
        let blank = chunk("JUNK", Data(repeating: 0, count: old.count - 8))
        let expected = pcm + blank + audio + info(opaque + unchanged + tag("INAM", "A"))
        XCTAssertEqual(try Data(contentsOf: copy), wave(expected))
        XCTAssertEqual(try WaveInfoTags.read(from: copy), next)
        XCTAssertEqual(try Data(contentsOf: original), source)
    }

    func testClearTrailingListRestoresUntaggedFileAndIdenticalCopyIsExact() throws {
        let (original, copy) = try pair()
        let originalInfo = info(tag("IART", "Y") + tag("INAM", "Title"))
        let source = wave(pcm + audio + originalInfo)
        try source.write(to: original)
        try WaveInfoTags.copy(from: original, to: copy, applying: .init(title: "Title", artist: "Y"))
        XCTAssertEqual(try Data(contentsOf: copy), source)
        let erased = copy.deletingLastPathComponent().appendingPathComponent("cleared.wav")
        try WaveInfoTags.copy(from: copy, to: erased, applying: .init())
        XCTAssertEqual(try Data(contentsOf: erased), wave(pcm + audio))
        XCTAssertEqual(try WaveInfoTags.read(from: erased), .init())
    }

    func testAppFloatWaveFormatExWithFactAndLargeData() throws {
        let (original, copy) = try pair()
        let format = chunk("fmt ", Data([3,0,2,0,128,187,0,0,0,220,5,0,8,0,32,0,0,0]))
        let frames: UInt32 = 65_537
        var samples = Data(repeating: 0, count: 8 * Int(frames))
        samples.replaceSubrange((samples.count - 4)..<samples.count, with: little(Float(0.125).bitPattern))
        let body = format + chunk("fact", little(frames)) + chunk("data", samples)
        try wave(body).write(to: original)
        try WaveInfoTags.copy(from: original, to: copy, applying: .init(comment: "尾"))
        XCTAssertEqual(try Data(contentsOf: copy), wave(body + info(tag("ICMT", "尾"))))
    }

    func testExtensiblePCMAndIEEEFloat() throws {
        for code: UInt8 in [1,3] {
            let (original, copy) = try pair()
            let extended = Data([254,255,2,0,128,187,0,0,0,220,5,0,8,0,32,0,22,0,
                                 code == 1 ? 24 : 32,0,3,0,0,0,code,0,0,0,0,0,16,0,128,0,0,170,0,56,155,113])
            let body = chunk("fmt ", extended) + chunk("data", Data(repeating: 0, count: 32))
            try wave(body).write(to: original)
            try WaveInfoTags.copy(from: original, to: copy, applying: .init(genre: "FX"))
            XCTAssertEqual(try Data(contentsOf: copy), wave(body + info(tag("IGNR", "FX"))))
            var invalid = extended
            invalid[39] = 0
            try reject(wave(chunk("fmt ", invalid) + chunk("data", Data(repeating: 0, count: 32))))
        }
    }

    private func reject(_ invalid: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let (original, copy) = try pair()
        try invalid.write(to: original)
        XCTAssertThrowsError(try WaveInfoTags.read(from: original), file: file, line: line)
        XCTAssertThrowsError(try WaveInfoTags.copy(from: original, to: copy, applying: .init(title: "X")),
                             file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: original), invalid, file: file, line: line)
    }

    func testMalformedAmbiguousUnsupportedAndTruncatedFilesFailClosed() throws {
        let base = pcm + audio
        try reject(Data())
        try reject(Data(wave(base).dropLast()))
        try reject(wave(base) + Data([1]))
        try reject(wave(audio + pcm))
        try reject(wave(pcm + pcm + audio))
        try reject(wave(pcm + chunk("data", Data())))
        try reject(wave(base + audio))
        try reject(wave(base + chunk("LIST", Data("wavl".utf8))))
        try reject(wave(base + chunk("id3 ", Data("ID3".utf8))))
        try reject(wave(base + chunk("CSET", Data([228,4,0,0,0,0,0,0]))))
        try reject(wave(pcm + chunk("fact", little(UInt32(4))) + audio))
        try reject(wave(pcm + Data("data".utf8) + little(UInt32.max)))
        var wrong = pcm
        wrong[8] = 7
        try reject(wave(wrong + audio))
        wrong = pcm
        wrong[16] = 2
        try reject(wave(wrong + audio))
        var broken = Data("RF64".utf8)
        broken += wave(base).dropFirst(4)
        try reject(broken)
    }

    func testDuplicateTruncatedInvalidAndExcessiveTagsFailClosed() throws {
        let base = pcm + audio
        let title = tag("INAM", "One")
        try reject(wave(base + info(title + title)))
        try reject(wave(base + info(title) + info(tag("IART", "Two"))))
        try reject(wave(base + info(chunk("INAM", Data([65,0,66,0])))))
        try reject(wave(base + info(chunk("INAM", Data([0xff,0])))))
        try reject(wave(base + info(tag("ICMT", "Line\nBreak"))))
        try reject(wave(base + info(Data("INAM".utf8) + little(UInt32.max))))
        try reject(wave(base + info(Data(title.dropLast()))))
        try reject(wave(base + info(chunk("XTRA", Data(repeating: 0, count: 1_048_576)))))
    }

    func testDestinationCollisionsAndSymlinksNeverOverwriteAnyFile() throws {
        let (original, copy) = try pair()
        let source = wave(pcm + audio)
        try source.write(to: original)
        let existing = Data([0x5a])
        try existing.write(to: copy)
        let link = copy.deletingLastPathComponent().appendingPathComponent("reference.wav")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        for dest in [original, copy, link] {
            XCTAssertThrowsError(try WaveInfoTags.copy(from: original, to: dest, applying: .init(title: "X")))
        }
        let unused = copy.deletingLastPathComponent().appendingPathComponent("unused.wav")
        XCTAssertThrowsError(try WaveInfoTags.read(from: link))
        XCTAssertThrowsError(try WaveInfoTags.copy(from: link, to: unused, applying: .init()))
        XCTAssertThrowsError(try WaveInfoTags.copy(from: original, to: unused, applying: .init(title: "X\0Y")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: unused.path))
        XCTAssertEqual(try Data(contentsOf: original), source)
        XCTAssertEqual(try Data(contentsOf: copy), existing)
    }

    func testCancellationNeverPublishesAFile() async throws {
        let (original, copy) = try pair()
        try wave(pcm + audio).write(to: original)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            XCTAssertThrowsError(try WaveInfoTags.read(from: original)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try WaveInfoTags.copy(from: original, to: copy, applying: .init())) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        try await task.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    }
}
