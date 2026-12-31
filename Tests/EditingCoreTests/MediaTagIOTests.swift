// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MediaTagIOTests: XCTestCase {
    private func staging(_ body: (URL, URL, Data) throws -> Void) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let bytes = Data(repeating: 19, count: 730_001) + Data([99, 32, 99])
        try bytes.write(to: source, options: .withoutOverwriting)
        try body(source, folder.appendingPathComponent("out"), bytes)
    }

    func testCopyAndVerificationAcrossBuffers() throws {
        try staging { input, output, data in
            try MediaTagIO.read(input) { source in
                XCTAssertEqual(source.count, data.count)
                XCTAssertEqual(try source.bytes(at: 0, count: 0), Data())
                try MediaTagIO.write(to: output, source: source) { destination in
                    try destination.append(Data([0, 1]))
                    try source.copy(3..<source.count, to: destination)
                    XCTAssertEqual(destination.count, data.count - 1)
                } verify: { copy in
                    XCTAssertTrue(try source.equals(3..<source.count, other: copy, at: 2))
                    XCTAssertFalse(try source.equals(0..<4, other: copy, at: 0))
                }
            }
            XCTAssertEqual(try Data(contentsOf: input), data)
            XCTAssertEqual(try Data(contentsOf: output), Data([0, 1]) + data.dropFirst(3))
        }
    }

    func testFailedVerificationAndCancellationDoNotLeaveCopies() throws {
        try staging { input, output, data in
            try MediaTagIO.read(input) { source in
                for abortWriting in [true, false] {
                    XCTAssertThrowsError(try MediaTagIO.write(to: output, source: source) { dest in
                        try dest.append(Data([1]))
                        if abortWriting { throw CancellationError() }
                    } verify: { _ in throw CocoaError(.fileReadCorruptFile) })
                    XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
                }
                XCTAssertThrowsError(try source.bytes(at: -1, count: 1))
                XCTAssertThrowsError(try source.bytes(at: 1, count: .max))
                XCTAssertThrowsError(try source.bytes(at: .max, count: 1))
                XCTAssertThrowsError(try source.bytes(at: source.count, count: 1))
            }
            XCTAssertEqual(try Data(contentsOf: input), data)
        }
    }

    func testExistingFilesAndLinksAreNeverOverwrittenOrFollowed() throws {
        try staging { input, output, data in
            let fm = FileManager.default
            let alias = output.appendingPathExtension("link")
            try fm.createSymbolicLink(at: alias, withDestinationURL: input.deletingLastPathComponent())
            XCTAssertThrowsError(try MediaTagIO.read(alias.appendingPathComponent("source")) { _ in })
            try fm.createSymbolicLink(at: output, withDestinationURL: input)
            XCTAssertThrowsError(try MediaTagIO.read(output) { _ in })
            try MediaTagIO.read(input) { source in
                for target in [input, output, alias.appendingPathComponent("new")] {
                    XCTAssertThrowsError(try MediaTagIO.write(to: target, source: source) { w in
                        try w.append(Data([7]))
                    } verify: { _ in })
                }
            }
            XCTAssertEqual(try Data(contentsOf: input), data)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: output.path), input.path)
        }
    }

    func testReplacementWhileVerifyingFailsClosedAndDoesNotDeleteStranger() throws {
        try staging { input, output, _ in
            let fm = FileManager.default
            let replacement = Data([8, 9])
            XCTAssertThrowsError(try MediaTagIO.read(input) { source in
                try MediaTagIO.write(to: output, source: source) { dest in
                    try dest.append(Data([1, 2]))
                } verify: { _ in
                    try fm.removeItem(at: output)
                    try replacement.write(to: output, options: .withoutOverwriting)
                }
            })
            XCTAssertEqual(try Data(contentsOf: output), replacement)
        }
    }
}
