// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class JPEGInfoTagsTests: XCTestCase {
    // Synthetic 3 x 2 JPEGs from libjpeg, one grayscale scan and ten progressive RGB scans.
    private let baseline = Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsK
        CwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/wAALCAACAAMBAREA/8QAFAABAAAAAAAA
        AAAAAAAAAAAACP/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8ANT//2Q==
        """, options: .ignoreUnknownCharacters)!
    private let progressive = Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsK
        CwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQU
        FBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wgARCAACAAMDASIA
        AhEBAxEB/8QAFQABAQAAAAAAAAAAAAAAAAAAAAj/xAAVAQEBAAAAAAAAAAAAAAAAAAAFBv/aAAwD
        AQACEAMQAAABnEH2H//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAQUCf//EABQRAQAAAAAA
        AAAAAAAAAAAAAAD/2gAIAQMBAT8Bf//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQIBAT8Bf//E
        ABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEABj8Cf//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAI
        AQEAAT8hf//aAAwDAQACAAMAAAAQ8//EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQMBAT8Qf//E
        ABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQIBAT8Qf//EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAI
        AQEAAT8Qf//Z
        """, options: .ignoreUnknownCharacters)!

    private let signature = Data("Photoshop 3.0\0".utf8)
    private let charset = Data([28, 1, 90, 0, 3, 27, 37, 71])
    private let version = Data([28, 2, 0, 0, 2, 0, 4])
    private let keyword = Data([28, 2, 25, 0, 3, 97, 98, 99])

    private func paths(_ input: Data) throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.jpg")
        try input.write(to: source)
        return (source, folder.appendingPathComponent("copy.jpg"))
    }

    private func marker(_ code: UInt8, _ body: Data) -> Data {
        let length = body.count + 2
        return Data([255, code, UInt8(length >> 8), UInt8(length & 255)]) + body
    }

    private func irb(_ record: Data) -> Data {
        // A nonempty Pascal name and a nonzero alignment byte in the source.
        let header = Data([56, 66, 73, 77, 4, 4, 2, 80, 83, 7, 0, 0, UInt8(record.count >> 8), UInt8(record.count & 255)])
        return header + record + Data(repeating: 0, count: record.count % 2)
    }

    private func photo(_ metadata: Data) -> Data {
        baseline.prefix(20) + metadata + baseline.dropFirst(20)
    }

    private func assertRejected(_ data: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let (source, output) = try paths(data)
        XCTAssertThrowsError(try JPEGInfoTags.read(from: source), file: file, line: line)
        XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: output, applying: .init(title: "x")),
                             file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: source), data, file: file, line: line)
    }

    func testFreshUTF8ResourceUsesInteroperableIdentifiersAndPreservesScans() throws {
        let tags = MediaTagFields(title: "Я", artist: "A", comment: "Q", copyright: "C")
        var iim = charset + version
        iim.append(contentsOf: [28, 2, 5, 0, 2, 208, 175])
        iim.append(contentsOf: [28, 2, 80, 0, 1, 65])
        iim.append(contentsOf: [28, 2, 116, 0, 1, 67])
        iim.append(contentsOf: [28, 2, 120, 0, 1, 81])
        let header = Data([56, 66, 73, 77, 4, 4, 0, 0, 0, 0, 0, UInt8(iim.count)])
        let expected = marker(0xed, signature + header + iim)
        for input in [baseline, progressive] {
            let (source, output) = try paths(input)
            XCTAssertEqual(try JPEGInfoTags.read(from: source), MediaTagFields())
            try JPEGInfoTags.copy(from: source, to: output, applying: tags)
            XCTAssertEqual(try JPEGInfoTags.read(from: output), tags)
            XCTAssertEqual(try Data(contentsOf: source), input)
            XCTAssertEqual(try Data(contentsOf: output), input.prefix(20) + expected + input.dropFirst(20))
        }
    }

    func testEditingAndClearingPreserveOtherResourcesKeywordsAndMetadata() throws {
        let exif = marker(0xe1, Data("Exif\0\0II*\0\u{8}\0\0\0\0\0\0\0\0\0".utf8))
        let xmp = marker(0xe1, Data("http://ns.adobe.com/xap/1.0/\0<x>keep</x>".utf8))
        let prefix = Data([56, 66, 73, 77, 4, 10, 0, 0, 0, 0, 0, 1, 1, 0])
        let suffix = Data([56, 66, 73, 77, 9, 12, 0, 0, 0, 0, 0, 3, 0, 255, 7, 0])
        let oldTitle = Data([28, 2, 5, 0, 3, 111, 108, 100])
        let resource = irb(version + oldTitle + keyword)
        let input = photo(exif + xmp + marker(0xed, signature + prefix + resource + suffix))
        let (source, copy) = try paths(input)
        let original = try JPEGInfoTags.read(from: source)
        XCTAssertEqual(original.title, "old")
        try JPEGInfoTags.copy(from: source, to: copy, applying: original)
        XCTAssertEqual(try Data(contentsOf: copy), input)
        let revised = source.deletingLastPathComponent().appendingPathComponent("revised.jpg")
        let updated = MediaTagFields(artist: "Лена", comment: "Весна")
        try JPEGInfoTags.copy(from: copy, to: revised, applying: updated)
        XCTAssertEqual(try JPEGInfoTags.read(from: revised), updated)
        let result = try Data(contentsOf: revised)
        for block in [exif, xmp, prefix, suffix, keyword, charset] {
            XCTAssertNotNil(result.range(of: block))
        }
        XCTAssertNil(result.range(of: oldTitle))
        let cleared = source.deletingLastPathComponent().appendingPathComponent("cleared.jpg")
        try JPEGInfoTags.copy(from: revised, to: cleared, applying: .init())
        XCTAssertEqual(try JPEGInfoTags.read(from: cleared), MediaTagFields())
        let remaining = irb(charset + version + keyword)
        let expected = photo(exif + xmp + marker(0xed, signature + prefix + remaining + suffix))
        XCTAssertEqual(try Data(contentsOf: cleared), expected)
        XCTAssertEqual(try Data(contentsOf: source), input)
    }

    func testLengthLimitsAreBytesAndDoNotTruncate() throws {
        let (source, output) = try paths(progressive)
        let max = MediaTagFields(title: String(repeating: "я", count: 32),
                                 artist: String(repeating: "я", count: 16),
                                 comment: String(repeating: "я", count: 1000),
                                 copyright: String(repeating: "я", count: 64))
        for bad in [MediaTagFields(title: max.title + "a"), .init(artist: max.artist + "a"),
                    .init(comment: max.comment + "a"), .init(copyright: max.copyright + "a"),
                    .init(title: "bad\u{0}tag"), .init(album: "x"), .init(genre: "x"), .init(date: "x")] {
            XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: output, applying: bad))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        }
        try JPEGInfoTags.copy(from: source, to: output, applying: max)
        XCTAssertEqual(try JPEGInfoTags.read(from: output), max)
    }

    func testInvalidLengthsCharsetsRepeatedBylinesAndDigestPreventEditing() throws {
        let byline = Data([28, 2, 80, 0, 1, 65])
        let digest = Data([56, 66, 73, 77, 4, 37, 0, 0, 0, 0, 0, 16]) + Data(repeating: 0, count: 16)
        let malformed = [Data([28, 2, 5, 255, 255]), Data([28, 2, 5, 0, 3, 65]),
                         byline + byline, Data([28, 2, 5, 0, 1, 255])]
        for field in malformed {
            try assertRejected(photo(marker(0xed, signature + irb(charset + version + field))))
        }
        let ambiguous = irb(version + Data([28, 2, 5, 0, 2, 208, 175]))
        let normal = irb(charset + version + byline)
        for block in [ambiguous, normal + digest, normal + normal, Data(normal.dropLast()), charset] {
            try assertRejected(photo(marker(0xed, signature + block)))
        }
        let segment = marker(0xed, signature + normal)
        try assertRejected(photo(segment + segment))
    }

    func testRejectsTruncationTrailingMediaMPOAndInvalidStructure() throws {
        for end in [0, 1, 2, 4, 19, 88, 100, 146, 156, 157, 158, 159] {
            try assertRejected(Data(baseline.prefix(end)))
        }
        try assertRejected(baseline + progressive)
        try assertRejected(photo(marker(0xe2, Data("MPF\0".utf8))))
        try assertRejected(photo(marker(0xeb, Data("JP".utf8))))
        try assertRejected(photo(Data([255, 237, 0, 1])))
        try assertRejected(photo(Data([255, 237, 255, 255])))
        try assertRejected(photo(Data([255, 216])))
        try assertRejected(Data([255, 216, 255, 217]))
        try assertRejected(Data(baseline.prefix(156)) + Data([255, 217]))
    }

    func testDoesNotSplitAnOverflowingPhotoshopResourceOrReadOversizedFiles() throws {
        // Valid but almost full 8BIM resource, too large to add one more resource.
        let opaque = Data([56, 66, 73, 77, 12, 21, 0, 0, 0, 0, 255, 206]) + Data(repeating: 3, count: 65486)
        let input = photo(marker(0xed, signature + opaque))
        let (source, output) = try paths(input)
        XCTAssertEqual(try JPEGInfoTags.read(from: source), MediaTagFields())
        XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: output, applying: .init(title: "x")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertEqual(try Data(contentsOf: source), input)
        let writer = try FileHandle(forWritingTo: source)
        try writer.truncate(atOffset: 32 * 1_024 * 1_024 + 1)
        try writer.close()
        XCTAssertThrowsError(try JPEGInfoTags.read(from: source))
        XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: output, applying: .init()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testCopyIsExclusiveEvenForAliasesAndSymlinks() throws {
        let (source, output) = try paths(baseline)
        let tags = MediaTagFields(title: "Draft")
        XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: source, applying: tags))
        try FileManager.default.createSymbolicLink(at: output, withDestinationURL: source)
        XCTAssertThrowsError(try JPEGInfoTags.read(from: output))
        XCTAssertThrowsError(try JPEGInfoTags.copy(from: source, to: output, applying: tags))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: output.path), source.path)
        XCTAssertEqual(try Data(contentsOf: source), baseline)
    }
}
