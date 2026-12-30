// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MediaIOEBMLProbeTests: XCTestCase {
    // The test corpus is generated, tiny and tracked in this repository.
    // Read only the same bounded prefix the production probe accepts.
    func testRealCodecDeclarationsFromWebMAndMatroskaCorpus() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("MediaIOCodecFixtures")
        let cases: [(String, MediaIOEBMLProbe.DocumentType, String, String?)] = [
            ("sample-av1.webm", .webm, "V_AV1", nil),
            ("sample-vp8.webm", .webm, "V_VP8", nil),
            ("sample-vp9.webm", .webm, "V_VP9", nil),
            ("sample-ffv1.mkv", .matroska, "V_MS/VFW/FOURCC", "FFV1")
        ]
        for (name, type, codec, fourCC) in cases {
            let file = try FileHandle(forReadingFrom: root.appendingPathComponent(name))
            defer { try? file.close() }
            let data = try XCTUnwrap(try file.read(upToCount: MediaIOEBMLProbe.maximumPrefixBytes))
            let evidence = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: data), name)
            XCTAssertEqual(evidence.documentType, type)
            let tracks = try XCTUnwrap(evidence.tracks, name)
            XCTAssertEqual(tracks.count, 1, name)
            XCTAssertEqual(tracks[0].number, 1, name)
            XCTAssertEqual(tracks[0].type, 1, name)
            XCTAssertEqual(tracks[0].codecID, codec, name)
            XCTAssertEqual(tracks[0].declaredVFWFourCC, fourCC, name)
        }
    }

    func testOwnedStagedPrefixNeverReadsTailOrChangesOriginal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let original = root.appendingPathComponent("original.webm")
        let expected = doc(tracks(track()))
        try expected.write(to: original)
        let stage = try MediaIOOwnedStage.create(in: root, filename: "misleading.mp4")
        try fm.copyItem(at: original, to: stage.file)
        let small = try MediaIOEBMLProbe.inspect(staged: stage)
        XCTAssertEqual(small.bytesRead, expected.count)
        XCTAssertEqual(small.evidence, MediaIOEBMLProbe.inspect(prefix: expected))
        // Sparse 128 MiB regular stage. Complete metadata precedes the tail;
        // the result reports actual bytes read, not whole-file byte length.
        let output = try FileHandle(forWritingTo: stage.file)
        try output.truncate(atOffset: 128 * 1024 * 1024)
        try output.close()
        let large = try MediaIOEBMLProbe.inspect(staged: stage)
        XCTAssertEqual(large.bytesRead, MediaIOEBMLProbe.maximumPrefixBytes)
        XCTAssertEqual(large.evidence, small.evidence)
        XCTAssertEqual(try stage.verifiedBytes(), 128 * 1024 * 1024)
        XCTAssertEqual(try Data(contentsOf: original), expected)
        let cancelled = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try MediaIOEBMLProbe.inspect(staged: stage); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        XCTAssertTrue(cancelled)
        try stage.discardChecked()
        let alias = try MediaIOOwnedStage.create(in: root, filename: "alias.webm")
        try fm.createSymbolicLink(at: alias.file, withDestinationURL: original)
        XCTAssertThrowsError(try MediaIOEBMLProbe.inspect(staged: alias))
        try alias.discardChecked()
        let empty = try MediaIOOwnedStage.create(in: root, filename: "empty.webm")
        try Data().write(to: empty.file)
        XCTAssertThrowsError(try MediaIOEBMLProbe.inspect(staged: empty))
        try empty.discardChecked()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["original.webm"])
        XCTAssertEqual(try Data(contentsOf: original), expected)
    }

    private func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        precondition(payload.count < 16_383)
        let size: [UInt8] = payload.count < 127 ? [0x80 | UInt8(payload.count)]
            : [0x40 | UInt8(payload.count >> 8), UInt8(payload.count & 255)]
        return id + size + payload
    }

    private func header(_ type: String = "webm") -> [UInt8] {
        element([0x1A,0x45,0xDF,0xA3], element([0x42,0x82], Array(type.utf8)))
    }

    private func track(number: UInt8 = 1, type: UInt8 = 1, codec: String = "V_VP9",
                       extra: [UInt8] = []) -> [UInt8] {
        element([0xAE], element([0xD7], [number]) + element([0x83], [type])
                + element([0x86], Array(codec.utf8)) + extra)
    }

    private func tracks(_ entries: [UInt8]) -> [UInt8] { element([0x16,0x54,0xAE,0x6B], entries) }
    private func doc(_ children: [UInt8], type: String = "webm") -> Data {
        // An unknown-size Segment can be used by a streaming writer.
        Data(header(type) + [0x18,0x53,0x80,0x67,0xFF] + children)
    }

    func testCompleteMultiTrackMetadataAndTruncationAtEveryByte() throws {
        let entries = track(codec: "V_AV1") + track(number: 2, type: 2, codec: "A_OPUS")
            + track(number: 3, type: 17, codec: "S_TEXT/UTF8")
        let data = doc(tracks(entries))
        let evidence = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: data))
        let all = try XCTUnwrap(evidence.tracks)
        XCTAssertEqual(all.map(\.number), [1,2,3])
        XCTAssertEqual(all.map(\.type), [1,2,17])
        XCTAssertEqual(all.map(\.codecID), ["V_AV1","A_OPUS","S_TEXT/UTF8"])
        // No partial inventory at any truncated byte of the header or Tracks.
        for n in 0..<data.count {
            XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: Data(data.prefix(n)))?.tracks, "prefix \(n)")
        }
        let knownSize = Data(header() + element([0x18,0x53,0x80,0x67], tracks(entries)))
        XCTAssertEqual(MediaIOEBMLProbe.inspect(prefix: knownSize), evidence)
    }

    func testMalformedAndSpoofedMetadataFailClosed() throws {
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: Data("V_VP9 webm".utf8)))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track()), type: "unknown")))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: Data([0,0x45,0xDF,0xA3])))
        let fakeTracksInPadding = doc(element([0xEC], tracks(track())))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: fakeTracksInPadding)?.tracks)
        let duplicateTrackNumbers = doc(tracks(track() + track(codec: "V_AV1")))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: duplicateTrackNumbers)?.tracks)
        let duplicateCodec = doc(tracks(track(extra: element([0x86], Array("V_AV1".utf8)))))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: duplicateCodec)?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(number: 0))))?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(codec: "V_\nBAD"))))?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc([0x16,0x54,0xAE,0x6B,0xFF] + track()))?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc([0x16,0x54,0xAE,0x6B,0x00]))?.tracks)
        // Declared child length extends beyond its containing Tracks element.
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks([0xAE,0xFE,0xD7,0x81,1])))?.tracks)
        // Unknown/oversized chunks are not scanned for a hidden Tracks ID.
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc([0xEC,0x01,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFE] + tracks(track())))?.tracks)
        let tooMany = (1...33).flatMap { track(number: UInt8($0)) }
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(tooMany)))?.tracks)
        let atLimit = (1...32).flatMap { track(number: UInt8($0)) }
        XCTAssertEqual(MediaIOEBMLProbe.inspect(prefix: doc(tracks(atLimit)))?.tracks?.count, 32)
    }

    func testEBMLStringTerminationDoesNotChangeDeclaredCodec() throws {
        let plain = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track()))))
        // RFC 8794 section 13: consume the complete element, but interpret
        // only bytes before the first NUL. The suffix may be old field data.
        for (type, codec) in [("webm\0", "V_VP9\0"),
                              ("webm\0\0", "V_VP9\0old"),
                              ("webm\0" + String(repeating: "x", count: 40),
                               "V_VP9\0" + String(repeating: "x", count: 90))] {
            XCTAssertEqual(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(codec: codec)), type: type)), plain)
        }
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track()), type: "\0webm")))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track()), type: "we\0bm")))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(codec: "\0V_VP9"))))?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(codec: "V_\nVP9\0"))))?.tracks)
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(track(codec: String(repeating: "V", count: 65) + "\0"))))?.tracks)
        // Binary VFW compression is exactly four bytes, never EBML text.
        var privateBytes = Array(repeating: UInt8(0), count: 40)
        privateBytes[0] = 40
        privateBytes.replaceSubrange(16..<20, with: [0x46,0x46,0,0x31])
        let binary = track(codec: "V_MS/VFW/FOURCC\0", extra: element([0x63,0xA2], privateBytes))
        let declared = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: doc(tracks(binary), type: "matroska\0"))?.tracks?.first)
        XCTAssertEqual(declared.codecID, "V_MS/VFW/FOURCC")
        XCTAssertNil(declared.declaredVFWFourCC)
    }

    func testLateTracksRemainUnknownOutsidePrefixEvenWithSeekHead() throws {
        // RFC 9559 section 6.1 permits Tracks after the first Cluster if an
        // early SeekHead references it. A metadata-only structural fixture,
        // not a playable media file. The probe never follows distant seeks.
        let tracksID: [UInt8] = [0x16,0x54,0xAE,0x6B]
        let infoID: [UInt8] = [0x15,0x49,0xA9,0x66]
        func seek(_ id: [UInt8], _ position: Int) -> [UInt8] {
            let pos = UInt32(position).bigEndian
            let data = withUnsafeBytes(of: pos) { Array($0) }
            return element([0x4D,0xBB], element([0x53,0xAB], id) + element([0x53,0xAC], data))
        }
        let info = element(infoID, [])
        let lateTracks = tracks(track(codec: "V_AV1"))
        let padding = (0..<5).flatMap { _ in element([0xEC], Array(repeating: UInt8(0), count: 16_000)) }
        // Four-octet Cluster ID, three-octet length, exact payload.
        let size = padding.count
        let cluster: [UInt8] = [0x1F,0x43,0xB6,0x75,0x20 | UInt8(size >> 16),UInt8((size >> 8) & 255),UInt8(size & 255)] + padding
        let seekID: [UInt8] = [0x11,0x4D,0x9B,0x74]
        let placeholder = element(seekID, seek(infoID, 0) + seek(tracksID, 0))
        let infoPosition = placeholder.count
        let tracksPosition = infoPosition + info.count + cluster.count
        let head = element(seekID, seek(infoID, infoPosition) + seek(tracksID, tracksPosition))
        XCTAssertEqual(head.count, placeholder.count)
        let data = doc(head + info + cluster + lateTracks, type: "matroska")
        XCTAssertGreaterThan(data.count, MediaIOEBMLProbe.maximumPrefixBytes)
        let evidence = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: data))
        XCTAssertEqual(evidence.documentType, .matroska)
        XCTAssertNil(evidence.tracks)
        // Control: a complete Cluster within the budget can be skipped.
        let smallCluster = element([0x1F,0x43,0xB6,0x75], [])
        XCTAssertEqual(MediaIOEBMLProbe.inspect(prefix: doc(info + smallCluster + lateTracks, type: "matroska"))?.tracks?.first?.codecID, "V_AV1")
    }

    func testPrefixBudgetAndVFWDeclaration() throws {
        // A complete header followed by padding exceeding the prefix budget.
        // 4 * (16,300 payload + 3 header) + 1,000 payload crosses 64 KiB.
        var padding: [UInt8] = []
        for _ in 0..<4 { padding += element([0xEC], Array(repeating: 0, count: 16_300)) }
        padding += element([0xEC], Array(repeating: 0, count: 1_000))
        let beyond = doc(padding + tracks(track()))
        XCTAssertGreaterThan(beyond.count, MediaIOEBMLProbe.maximumPrefixBytes)
        let limited = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: beyond))
        XCTAssertEqual(limited.documentType, .webm)
        XCTAssertNil(limited.tracks)
        var privateBytes = Array(repeating: UInt8(0), count: 40)
        privateBytes[0] = 40
        privateBytes.replaceSubrange(16..<20, with: "FFV1".utf8)
        let valid = track(codec: "V_MS/VFW/FOURCC", extra: element([0x63,0xA2], privateBytes))
        let declared = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: doc(tracks(valid), type: "matroska"))?.tracks?.first)
        XCTAssertEqual(declared.declaredVFWFourCC, "FFV1")
        privateBytes[0] = 41 // BITMAPINFOHEADER claims an absent byte.
        let malformed = track(codec: "V_MS/VFW/FOURCC", extra: element([0x63,0xA2], privateBytes))
        let generic = try XCTUnwrap(MediaIOEBMLProbe.inspect(prefix: doc(tracks(malformed), type: "matroska"))?.tracks?.first)
        XCTAssertEqual(generic.codecID, "V_MS/VFW/FOURCC")
        XCTAssertNil(generic.declaredVFWFourCC)
        privateBytes[0] = 40
        let unrelated = track(codec: "V_VP9", extra: element([0x63,0xA2], privateBytes))
        XCTAssertNil(MediaIOEBMLProbe.inspect(prefix: doc(tracks(unrelated)))?.tracks?.first?.declaredVFWFourCC)
    }
}
