// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class BatchCutoutProviderLeaseTests: XCTestCase {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("provider-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testBoundedOwnedCopyRetainsExactBytesAndRejectsSecondLease() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("user-original.png")
        let bytes = Data([1,2,3,4,5]); try bytes.write(to: source)
        let copies = root.appendingPathComponent("copies")
        var lease: BatchCutoutProviderLease? = try .copy(source, root: copies, maximumBytes: 5)
        let url = try XCTUnwrap(lease?.url)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(url.lastPathComponent, "source.bin")
        XCTAssertThrowsError(try BatchCutoutProviderLease.copy(source, root: copies, maximumBytes: 5))
        lease = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }

    func testGrowthAfterPreflightRefusedWithoutOversizedOrphan() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("provider.bin"), scratch = root.appendingPathComponent("copies")
        try Data([1,2,3,4]).write(to: source)
        XCTAssertThrowsError(try BatchCutoutProviderLease.copy(source, root: scratch, maximumBytes: 4) {
            let handle = try FileHandle(forWritingTo: source); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: Data([5]))
        }) { XCTAssertEqual($0 as? BatchCutoutProviderIssue, .sizeLimit) }
        XCTAssertEqual(try Data(contentsOf: source), Data([1,2,3,4,5]))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        XCTAssertThrowsError(try BatchCutoutProviderLease.copy(source, root: scratch, maximumBytes: 4))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    func testSymlinkRefusedAndAbandonedCleanupDoesNotFollowLinks() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source"), scratch = root.appendingPathComponent("copies")
        try Data([1,2,3]).write(to: source)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try BatchCutoutProviderLease.copy(link, root: scratch))
        let orphan = scratch.appendingPathComponent("provider-"+UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: orphan.appendingPathComponent("source.bin"), withDestinationURL: source)
        XCTAssertThrowsError(try BatchCutoutProviderLease.clearAbandoned(root: scratch))
        XCTAssertEqual(try Data(contentsOf: source), Data([1,2,3]))
        try FileManager.default.removeItem(at: orphan.appendingPathComponent("source.bin"))
        try Data([2]).write(to: orphan.appendingPathComponent("source.bin"))
        try BatchCutoutProviderLease.clearAbandoned(root: scratch)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }
    func testSameSizeOverwriteWithRestoredMtimeStillRefused() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("same-size.bin"), scratch = root.appendingPathComponent("copies")
        try Data([1,2,3,4]).write(to: source)
        let date = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)
        XCTAssertThrowsError(try BatchCutoutProviderLease.copy(source, root: scratch, maximumBytes: 4) {
            let handle = try FileHandle(forWritingTo: source); defer { try? handle.close() }
            try handle.seek(toOffset: 0); try handle.write(contentsOf: Data([4,3,2,1]))
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        }) { XCTAssertEqual($0 as? BatchCutoutProviderIssue, .changed) }
        XCTAssertEqual(try Data(contentsOf: source), Data([4,3,2,1]))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    func testReplacedProviderDirectoryNeverPublishesOrRetiresReplacement() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let source = root.appendingPathComponent("original.bin")
        let scratch = root.appendingPathComponent("copies")
        let moved = root.appendingPathComponent("moved")
        let original = Data([1, 2, 3, 4]), foreign = Data([9, 8, 7, 6])
        try original.write(to: source)
        var replacement: URL?
        var lease: BatchCutoutProviderLease?
        do {
            lease = try BatchCutoutProviderLease.copy(source, root: scratch, maximumBytes: 4) {
                let folder = try XCTUnwrap(fm.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil).first)
                try fm.moveItem(at: folder, to: moved)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                replacement = folder.appendingPathComponent("source.bin")
                try foreign.write(to: XCTUnwrap(replacement))
            }
            XCTAssertNotNil(lease)
            XCTFail("Replacement must not be published")
        } catch {
            XCTAssertEqual(error as? BatchCutoutProviderIssue, .changed)
        }
        lease = nil
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replacement)), foreign)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("source.bin")), original)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testLeaseReleasePreservesReplacementAfterRootMove() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let source = root.appendingPathComponent("original.bin")
        let scratch = root.appendingPathComponent("copies")
        let moved = root.appendingPathComponent("former-copies")
        let original = Data([1, 2, 3, 4]), foreign = Data([9, 8, 7, 6])
        try original.write(to: source)
        var lease: BatchCutoutProviderLease? = try .copy(source, root: scratch, maximumBytes: 4)
        let url = try XCTUnwrap(lease?.url)
        let child = url.deletingLastPathComponent().lastPathComponent
        try fm.moveItem(at: scratch, to: moved)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try foreign.write(to: url)
        lease = nil
        XCTAssertEqual(try Data(contentsOf: url), foreign)
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(child).appendingPathComponent("source.bin")), original)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

}
