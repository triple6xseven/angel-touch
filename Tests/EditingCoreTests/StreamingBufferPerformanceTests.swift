// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class StreamingBufferPerformanceTests: XCTestCase {
    private func fixture(_ body: (URL, URL, Data) throws -> Void) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source")
        let bytes = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 * 13 + $0 / 19) })
        var data = Data()
        for _ in 0..<161 { data.append(bytes) }
        data.append(contentsOf: [3, 5, 7, 9, 11])
        try data.write(to: source, options: .withoutOverwriting)
        try body(source, folder.appendingPathComponent("out"), data)
    }

    func testReadAndCompareExactPartialFinalBlock() throws {
        try fixture { input, output, data in
            try MediaTagIO.read(input) { source in
                let range = 13..<source.count
                try MediaTagIO.write(to: output, source: source) { writer in
                    try writer.append(Data([0, 1, 2]))
                    try source.copy(range, to: writer)
                    try source.copy(source.count..<source.count, to: writer)
                } verify: { copy in
                    XCTAssertTrue(try source.equals(range, other: copy, at: 3))
                    XCTAssertTrue(try source.equals(source.count..<source.count, other: copy, at: copy.count))
                    XCTAssertFalse(try source.equals(0..<4, other: copy, at: 0))
                    XCTAssertThrowsError(try source.equals(range, other: copy, at: 4))
                    XCTAssertEqual(try source.bytes(at: source.count - 5, count: 5), Data([3,5,7,9,11]))
                }
            }
            XCTAssertEqual(try Data(contentsOf: input), data)
            XCTAssertEqual(try Data(contentsOf: output), Data([0,1,2]) + data.dropFirst(13))
        }
    }

    func testFinalByteMismatchCannotPublishOutput() throws {
        try fixture { input, output, data in
            XCTAssertThrowsError(try MediaTagIO.read(input) { source in
                try MediaTagIO.write(to: output, source: source) { writer in
                    try source.copy(0..<(source.count - 1), to: writer)
                    try writer.append(Data([12]))
                } verify: { copy in
                    // All preceding blocks agree. Never compare a stale tail.
                    XCTAssertTrue(try source.equals(0..<(source.count - 1), other: copy, at: 0))
                    XCTAssertFalse(try source.equals(0..<source.count, other: copy, at: 0))
                    throw CocoaError(.fileReadCorruptFile)
                }
            })
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertEqual(try Data(contentsOf: input), data)
        }
    }
}
