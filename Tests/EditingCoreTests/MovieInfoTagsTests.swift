// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MovieInfoTagsTests: XCTestCase {
    // Hand-built atoms keep corruption tests independent of the writer.
    // These are tiny container fixtures, not a decodable AAC stream.
    private func word(_ value: Int) -> Data {
        Data([24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) })
    }

    private func id(_ value: String) -> Data {
        Data(value.unicodeScalars.map { UInt8($0.value) })
    }

    private func box(_ type: String, _ body: Data) -> Data {
        word(body.count + 8) + id(type) + body
    }

    private func item(_ key: String, _ value: String, kind: Int = 1, locale: Int = 0) -> Data {
        box(key, box("data", word(kind) + word(locale) + Data(value.utf8)))
    }

    private func metadata(_ items: Data, type: String = "mdir") -> Data {
        let header = word(0) + word(0) + id(type) + id("appl") + Data(repeating: 0, count: 9)
        return box("meta", word(0) + box("hdlr", header) + box("ilst", items))
    }

    private let samples = Data([9, 8, 7, 6, 5, 4, 3, 2])

    private func movie(
        first: Bool = false, userData: Data? = nil, brand: String = "M4A ",
        extra: Data = Data(), wide: Bool = false, offsetDelta: Int = 0,
        local: Bool = true, codec: String = "mp4a", count: Int = 2,
        constantSize: Int = 0
    ) -> Data {
        let fileType = box("ftyp", id(brand) + word(0) + id("isom"))
        let gap = box("free", Data([7, 8, 9]))
        let media = box("mdat", samples)
        func header(_ offset: Int) -> Data {
            let handler = box("hdlr", word(0) + word(0) + id("soun") + Data(repeating: 0, count: 13))
            let ref = box("url ", word(local ? 1 : 0))
            let dref = box("dinf", box("dref", word(0) + word(1) + ref))
            let sampleEntry = box(codec, word(0) + word(1) + Data(repeating: 0, count: 20))
            var tables = box("stsd", word(0) + word(1) + sampleEntry)
            tables += box("stts", word(0) + word(1) + word(2) + word(1024))
            tables += box("stsc", word(0) + word(1) + word(1) + word(2) + word(1))
            var sizes = word(0) + word(constantSize) + word(count)
            if constantSize == 0 { sizes += word(3) + word(5) }
            tables += box("stsz", sizes)
            let location = (wide ? word(0) : Data()) + word(offset)
            tables += box(wide ? "co64" : "stco", word(0) + word(1) + location)
            let minf = box("minf", dref + box("stbl", tables))
            let mdia = box("mdia", box("mdhd", Data(repeating: 0, count: 24)) + handler + minf)
            let track = box("trak", box("tkhd", Data(repeating: 0, count: 84)) + mdia)
            var body = box("mvhd", Data(repeating: 0, count: 100)) + track + extra
            if let userData { body += box("udta", userData) }
            return box("moov", body)
        }
        let start = fileType.count + gap.count + 8 + offsetDelta
        let moov = header(start + (first ? header(0).count : 0))
        return fileType + (first ? moov + gap + media : gap + media + moov)
    }

    private func files(_ body: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        try body(dir.appendingPathComponent("source.m4a"), dir.appendingPathComponent("copy.m4a"))
    }

    func testAddingAllSevenFieldsToUntaggedMP4AndM4ASamplesStaysLossless() throws {
        let tags = MediaTagFields(title: "Дубль 2", artist: "Åsa", album: "東京", genre: "🎞️",
                                  date: "2026-01-02", comment: "Día / #2", copyright: "© Автор")
        for first in [true, false] {
            for wide in [true, false] {
                try files { source, target in
                    let original = movie(first: first, brand: first ? "isom" : "M4A ", wide: wide,
                                         constantSize: wide ? 4 : 0)
                    try original.write(to: source)
                    XCTAssertEqual(try MovieInfoTags.read(from: source), MediaTagFields())
                    try MovieInfoTags.copy(from: source, to: target, applying: tags)
                    let result = try Data(contentsOf: target)
                    XCTAssertEqual(try MovieInfoTags.read(from: target), tags)
                    XCTAssertEqual(try Data(contentsOf: source), original)
                    XCTAssertEqual(original.range(of: box("mdat", samples)), result.range(of: box("mdat", samples)))
                    for (key, value) in [("©nam", tags.title), ("©ART", tags.artist), ("©alb", tags.album),
                                         ("©gen", tags.genre), ("©day", tags.date), ("©cmt", tags.comment),
                                         ("cprt", tags.copyright)] {
                        XCTAssertNotNil(result.range(of: item(key, value)))
                    }
                }
            }
        }
    }

    func testEditingFastStartDoesNotLeaveOldTextInPaddingOrDropArtwork() throws {
        let artwork = box("covr", box("data", word(13) + word(0) + Data([1, 0, 7, 0])))
        let unknown = item("----", "unknown tag") + item("©too", "custom encoder")
        let prior = item("©nam", "obsolete title") + item("©cmt", "remove this comment")
        let chapter = box("chpl", Data([0, 0, 0, 0, 0]))
        let original = movie(first: true, userData: chapter + metadata(unknown + prior + artwork))
        try files { source, target in
            try original.write(to: source)
            XCTAssertEqual(try MovieInfoTags.read(from: source),
                           MediaTagFields(title: "obsolete title", comment: "remove this comment"))
            let tags = MediaTagFields(title: "New")
            try MovieInfoTags.copy(from: source, to: target, applying: tags)
            let result = try Data(contentsOf: target)
            XCTAssertEqual(try MovieInfoTags.read(from: target), tags)
            XCTAssertNil(result.range(of: Data("obsolete title".utf8)))
            XCTAssertNil(result.range(of: Data("remove this comment".utf8)))
            for retained in [artwork, unknown, chapter] { XCTAssertNotNil(result.range(of: retained)) }
            let start = try XCTUnwrap(original.range(of: id("moov"))).upperBound
            let end = try XCTUnwrap(original.range(of: box("free", Data([7, 8, 9])))).lowerBound
            XCTAssertTrue(result[start..<end].allSatisfy { $0 == 0 })
            XCTAssertEqual(try Data(contentsOf: source), original)

            let empty = source.deletingLastPathComponent().appendingPathComponent("clear.m4a")
            try MovieInfoTags.copy(from: target, to: empty, applying: MediaTagFields())
            XCTAssertEqual(try MovieInfoTags.read(from: empty), MediaTagFields())
            XCTAssertNil(try Data(contentsOf: empty).range(of: item("©nam", "New")))
        }
    }

    func testMissingMetadataInUserDataAndEqualLengthEdits() throws {
        let unique = box("free", Data([4, 8, 15, 16, 23, 42]))
        for data in [unique, unique + metadata(item("©nam", "Old"))] {
            try files { source, target in
                let original = movie(first: true, userData: data)
                try original.write(to: source)
                try MovieInfoTags.copy(from: source, to: target, applying: MediaTagFields(title: "New"))
                let result = try Data(contentsOf: target)
                XCTAssertNotNil(result.range(of: unique))
                XCTAssertEqual(try MovieInfoTags.read(from: target).title, "New")
                if data != unique {
                    XCTAssertEqual(result, movie(first: true, userData: unique + metadata(item("©nam", "New"))))
                }
            }
        }
    }

    func testRejectsAmbiguousUnsupportedAndTruncatedSourcesWithoutPublishing() throws {
        let sample = item("©nam", "Old")
        let invalid = box("©nam", box("data", word(1) + word(0) + Data([0xff])))
        let malformed = [
            movie(userData: metadata(sample + sample)), movie(userData: metadata(invalid)),
            movie(userData: metadata(item("©ART", "x", kind: 2))),
            movie(userData: metadata(item("©day", "y", locale: 1))),
            movie(userData: metadata(sample, type: "mdta")),
            movie(userData: metadata(sample) + metadata(sample)),
            movie(userData: metadata(item("gnre", "7"))),
            movie(userData: metadata(word(0xffff_ffff) + id("©nam"))),
            movie(extra: box("mvex", Data())), movie(extra: metadata(sample)),
            movie(brand: "qt  "), movie() + box("mdat", samples), movie(local: false),
            movie() + box("moof", Data()), movie(codec: "enca"), movie(offsetDelta: -1),
            movie(wide: true, offsetDelta: 1), movie(count: 0xffff_ffff), movie(constantSize: 5),
            Data(movie().dropLast()), Data(), word(0xffff_ffff) + id("ftyp"), movie() + Data([0])
        ]
        for (index, input) in malformed.enumerated() {
            try files { source, target in
                try input.write(to: source)
                XCTAssertThrowsError(try MovieInfoTags.read(from: source), "case \(index)")
                XCTAssertThrowsError(try MovieInfoTags.copy(from: source, to: target,
                                                           applying: MediaTagFields(title: "New")), "case \(index)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
                XCTAssertEqual(try Data(contentsOf: source), input)
            }
        }
    }

    func testExclusiveCreateRejectsAliasingAndFieldsAreValidatedBeforeWriting() throws {
        try files { source, target in
            let original = movie()
            let fm = FileManager.default
            try original.write(to: source)
            let tags = MediaTagFields(title: "Changed")
            for title in [String(repeating: "x", count: 401), "line\nbreak", "NUL\u{0}"] {
                XCTAssertThrowsError(try MovieInfoTags.copy(from: source, to: target,
                                                           applying: MediaTagFields(title: title)))
                XCTAssertFalse(fm.fileExists(atPath: target.path))
            }
            XCTAssertThrowsError(try MovieInfoTags.copy(from: source, to: source, applying: tags))
            try fm.createSymbolicLink(at: target, withDestinationURL: source)
            XCTAssertThrowsError(try MovieInfoTags.read(from: target))
            XCTAssertThrowsError(try MovieInfoTags.copy(from: source, to: target, applying: tags))
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: target.path), source.path)
            try fm.removeItem(at: target)
            try samples.write(to: target)
            XCTAssertThrowsError(try MovieInfoTags.copy(from: source, to: target, applying: tags))
            XCTAssertEqual(try Data(contentsOf: target), samples)
            XCTAssertEqual(try Data(contentsOf: source), original)
        }
    }
}
