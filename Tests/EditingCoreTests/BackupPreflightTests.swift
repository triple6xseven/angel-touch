// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class BackupPreflightTests: XCTestCase {
    private func project(_ count: Int) -> Project {
        let assets = (0..<count).map { MediaAsset(filename: "clip-\($0).mov", kind: .video, durationTicks: 600) }
        return Project(assets: assets, clips: assets.prefix(1).map { Clip(assetID: $0.id, sourceDurationTicks: 600) })
    }

    func testCountsEveryOriginalWithoutLimitingTheEditorOrReadingAnOversizeDraft() throws {
        let allowed = project(512)
        let result = try BackupPreflight.evaluate(project: allowed, title: "Test") { _ in .bytes(10) }
        XCTAssertTrue(result.fitsFormat)
        XCTAssertEqual(result.unusedOriginals, 511)
        XCTAssertEqual(result.payloadBytes, 5_120)
        let draft = project(513)
        let original = draft
        XCTAssertNoThrow(try draft.validate())
        let manifestEntries = draft.assets.map { PortableDraftManifest.Original(id: $0.id, byteCount: 10) }
        XCTAssertThrowsError(try PortableDraftManifest(title: "Test", project: draft, originals: manifestEntries)) {
            XCTAssertEqual($0 as? PortableDraftManifest.Issue, .invalidManifest)
        }
        let blocked = try BackupPreflight.evaluate(project: draft, title: "Test") { _ in
            XCTFail("No metadata needed once the count exceeds the format")
            return .unknown
        }
        XCTAssertEqual(blocked.issues, [.originalCount])
        XCTAssertNil(blocked.payloadBytes)
        XCTAssertNil(blocked.archiveBytes)
        XCTAssertEqual(draft, original)
    }

    func testPayloadBoundaryIncludesHeaderAndChecksumsOnlyInFinalSize() throws {
        let draft = project(2)
        let maximum: UInt64 = 4_294_967_296
        let first = draft.assets[0].id
        for size in [maximum - 1, maximum, .max] {
            let result = try BackupPreflight.evaluate(project: draft, title: "A / B") {
                .bytes($0.id == first ? size : 1)
            }
            if size < maximum {
                let lengths = draft.assets.map {
                    PortableDraftManifest.Original(id: $0.id, byteCount: $0.id == first ? size : 1)
                }
                let manifest = try PortableDraftManifest(title: "A / B", project: draft, originals: lengths)
                let bytes = try manifest.encoded().count
                XCTAssertEqual(result.manifestBytes, bytes)
                XCTAssertEqual(result.archiveBytes, try manifest.archiveByteCount(manifestBytes: bytes))
                XCTAssertEqual(result.payloadBytes, maximum)
                XCTAssertTrue(result.fitsFormat)
            } else {
                XCTAssertEqual(result.issues, [.payload])
                XCTAssertNil(result.manifestBytes)
                XCTAssertNil(result.archiveBytes)
                if size == .max { XCTAssertNil(result.payloadBytes) }
            }
        }
    }

    func testManifestAtEightMiBAndOneByteAboveUsesActualProjectJSON() throws {
        // Fill a legal two-source transcript with single-byte characters.
        var draft = project(2)
        for i in draft.assets.indices {
            draft.assets[i].durationTicks = 4_096
            draft.assets[i].captionCues = (0..<4_096).map {
                CaptionCue(startTicks: Int64($0), durationTicks: 1, text: "a")
            }
        }
        let lengths = draft.assets.map { PortableDraftManifest.Original(id: $0.id, byteCount: 1) }
        let base = try PortableDraftManifest(title: "A", project: draft, originals: lengths)
        let limit = 8_388_608
        var left = limit - (try base.encoded().count)
        for i in draft.assets.indices {
            var cues = try XCTUnwrap(draft.assets[i].captionCues)
            for j in cues.indices {
                let count = min(left, CaptionCue.maximumTextUTF8Bytes - 1)
                cues[j].text += String(repeating: "b", count: count)
                left -= count
            }
            draft.assets[i].captionCues = cues
        }
        XCTAssertEqual(left, 0)
        let exact = try BackupPreflight.evaluate(project: draft, title: "A") { _ in .bytes(1) }
        XCTAssertEqual(exact.manifestBytes, limit)
        XCTAssertTrue(exact.fitsFormat)
        let excess = try BackupPreflight.evaluate(project: draft, title: "AA") { _ in .bytes(1) }
        XCTAssertEqual(excess.issues, [.manifest])
        XCTAssertEqual(excess.manifestBytes, limit + 1)
        XCTAssertNil(excess.archiveBytes)
        XCTAssertThrowsError(try PortableDraftManifest(title: "AA", project: draft, originals: lengths).encoded())
    }

    func testUnknownIsNeitherZeroNorAValidArchive() throws {
        let draft = project(5)
        var entries: [BackupPreflight.Original] = [.unknown, .missing, .unsafe, .bytes(0), .bytes(.max)]
        let result = try BackupPreflight.evaluate(project: draft, title: "Test") { _ in entries.removeFirst() }
        XCTAssertEqual(result.issues, [.unknown, .missing, .unsafe, .empty, .payload])
        XCTAssertEqual(result.unresolvedOriginals, 4)
        XCTAssertNil(result.payloadBytes)
        XCTAssertNil(result.manifestBytes)
        XCTAssertFalse(result.fitsFormat)
    }

    func testReadErrorsRemainUnknownAndCancellationEscapes() throws {
        let draft = project(1)
        let unreadable = try BackupPreflight.evaluate(project: draft, title: "Test") { _ in
            throw CocoaError(.fileReadNoPermission)
        }
        XCTAssertEqual(unreadable.issues, [.unknown])
        XCTAssertNil(unreadable.payloadBytes)
        XCTAssertThrowsError(try BackupPreflight.evaluate(project: draft, title: "Test") { _ in
            throw CancellationError()
        }) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testExactTitleAndEscapedFilenamesMatchTheArchiveWriter() throws {
        var draft = project(1)
        draft.assets[0].filename = "🎬 \"shot 01\".mov"
        let entry = PortableDraftManifest.Original(id: draft.assets[0].id, byteCount: 123)
        for title in ["Дубль / 1", String(repeating: "A", count: 80),
                      String(repeating: "B", count: 81), "Line\nbreak", " "] {
            let expected = try? PortableDraftManifest(title: title, project: draft, originals: [entry]).encoded()
            let report = try BackupPreflight.evaluate(project: draft, title: title) { _ in
                XCTAssertNotNil(expected)
                return .bytes(123)
            }
            XCTAssertEqual(report.manifestBytes, expected?.count)
            XCTAssertEqual(report.fitsFormat, expected != nil)
            XCTAssertEqual(report.issues.contains(.invalidTitle), expected == nil)
        }
    }

    func testInvalidInputsRefusedBeforeLookingUpPathsAndEmptyDraftMatchesWriter() throws {
        var draft = project(1)
        draft.assets[0].filename = "../escape"
        let report = try BackupPreflight.evaluate(project: draft, title: " \n ") { _ in
            XCTFail("Invalid input must never reach path resolution")
            return .unknown
        }
        XCTAssertEqual(report.issues, [.invalidProject, .invalidTitle])
        let empty = try BackupPreflight.evaluate(project: Project(), title: "Empty") { _ in .unknown }
        XCTAssertTrue(empty.fitsFormat)
        XCTAssertEqual(empty.payloadBytes, 0)
    }
}

#if canImport(Darwin) || canImport(Glibc)
extension BackupPreflightTests {
    func testUnlinkedMediaDirectoriesAndUnsafeBasenames() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var asset = project(1).assets[0]
        let media = root.appendingPathComponent("ZXC-Media")
        let folder = media.appendingPathComponent(asset.id.uuidString).appendingPathComponent("original")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let leaf = folder.appendingPathComponent(asset.filename)
        try fm.createDirectory(at: leaf, withIntermediateDirectories: false)
        XCTAssertEqual(BackupPreflight.observe(asset, support: root), .unsafe)
        try fm.removeItem(at: leaf)
        try Data().write(to: leaf)
        XCTAssertEqual(BackupPreflight.observe(asset, support: root), .bytes(0))
        for name in ["..", "../name", "a\\b", "a\u{0}b", "/tmp/file", "/\u{0301}hidden", ".", ""] {
            asset.filename = name
            XCTAssertEqual(BackupPreflight.observe(asset, support: root), .unsafe)
        }
        let linked = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: linked, withDestinationURL: root)
        XCTAssertEqual(BackupPreflight.observe(project(1).assets[0], support: linked), .unsafe)
    }

    func testMetadataProbeDoesNotFollowLinksOrCreateMissingFolders() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let asset = project(1).assets[0]
        func read() -> BackupPreflight.Original { BackupPreflight.observe(asset, support: root) }
        XCTAssertEqual(read(), .missing)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        let media = root.appendingPathComponent("ZXC-Media")
        let folder = media.appendingPathComponent(asset.id.uuidString).appendingPathComponent("original")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let leaf = folder.appendingPathComponent(asset.filename)
        let witness = root.appendingPathComponent("untouched")
        try Data([1, 2, 3]).write(to: witness)
        try fm.createSymbolicLink(at: leaf, withDestinationURL: witness)
        XCTAssertEqual(read(), .unsafe)
        try fm.removeItem(at: leaf)
        try Data([4, 5]).write(to: leaf)
        XCTAssertEqual(read(), .bytes(2))
        XCTAssertEqual(read(), .bytes(2))
        let moved = root.appendingPathComponent("other")
        try fm.moveItem(at: media, to: moved)
        try fm.createSymbolicLink(at: media, withDestinationURL: moved)
        XCTAssertEqual(read(), .unsafe)
        XCTAssertEqual(try Data(contentsOf: witness), Data([1, 2, 3]))
    }
}
#endif
