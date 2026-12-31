// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class BackupPreflightTests: XCTestCase {
    private func project(_ count: Int) -> Project {
        let assets = (0..<count).map { MediaAsset(filename: "clip-\($0).mov", kind: .video, durationTicks: 600) }
        return Project(assets: assets, clips: assets.prefix(1).map { Clip(assetID: $0.id, sourceDurationTicks: 600) })
    }

    func testDocumentPreflightCountsSharedAndInactiveReferencesExactlyOnce() throws {
        let original=project(3)
        var document=try ProjectDocument(legacy:original)
        let first=document.activeSequenceID
        let legacy=try BackupPreflight.evaluate(document:document,title:"Whole"){_ in .bytes(10)}
        XCTAssertEqual(legacy,try BackupPreflight.evaluate(project:original,title:"Whole"){_ in .bytes(10)})
        let second=try document.create(title:"Alt",canvasWidth:640,canvasHeight:360)
        var edit=document.activeProject
        edit.clips=[Clip(assetID:original.assets[0].id,sourceDurationTicks:600),
                    Clip(assetID:original.assets[1].id,sourceDurationTicks:600,timelineStartTicks:600)]
        try document.commitActive(edit,expectedSequenceID:second)
        try document.select(first)
        var measured:[UUID]=[]
        let result=try BackupPreflight.evaluate(document:document,title:"Whole"){asset in
            measured.append(asset.id);return .bytes(10)
        }
        XCTAssertEqual(measured,original.assets.map(\.id))
        XCTAssertEqual(result.items.map(\.clipCount),[2,1,0])
        XCTAssertEqual(result.unusedOriginals,1);XCTAssertEqual(result.payloadBytes,30)
        let manifest=try PortableDraftManifest(title:"Whole",document:document,originals:original.assets.map{.init(id:$0.id,byteCount:10)})
        let manifestBytes=try manifest.encoded().count
        XCTAssertTrue(result.fitsFormat)
        XCTAssertEqual(result.manifestBytes,manifestBytes)
        XCTAssertEqual(result.archiveBytes,try manifest.archiveByteCount(manifestBytes:manifestBytes))
    }

    func testCountsEveryOriginalWithoutLimitingTheEditorOrReadingAnOversizeDraft() throws {
        let allowed = project(512)
        let result = try BackupPreflight.evaluate(project: allowed, title: "Test") { _ in .bytes(10) }
        XCTAssertTrue(result.fitsFormat)
        XCTAssertEqual(result.items.count, 512)
        XCTAssertEqual(result.items.last?.position, 512)
        XCTAssertEqual(result.matchingOriginals(filter: .unused).count, 511)
        XCTAssertTrue(result.matchingOriginals(filter: .unverified).isEmpty)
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
        XCTAssertTrue(blocked.items.isEmpty)
        XCTAssertNil(blocked.payloadBytes)
        XCTAssertNil(blocked.archiveBytes)
        XCTAssertEqual(draft, original)
    }

    func testBrowseUsesOneMeasurementPerOriginalAndRetainsDuplicateBasenames() throws {
        var draft = project(6)
        draft.assets[0].filename = "Сцена.mov"
        draft.assets[1].filename = "Сцена.mov"
        draft.assets[2].filename = "Café.mov"
        draft.assets[3].filename = "silence.wav"
        draft.assets[4].filename = "interview.mov"
        draft.assets[5].filename = "archive.mov"
        draft.clips += [
            Clip(assetID: draft.assets[0].id, sourceDurationTicks: 600, timelineStartTicks: 600),
            Clip(assetID: draft.assets[2].id, sourceDurationTicks: 600, timelineStartTicks: 1200)
        ]
        let measurements: [BackupPreflight.Original] = [
            .missing, .bytes(2_097_152), .bytes(2_097_152), .bytes(0), .unknown, .unsafe
        ]
        var observed: [UUID] = []
        let report = try BackupPreflight.evaluate(project: draft, title: "Test") { asset in
            observed.append(asset.id)
            return measurements[observed.count - 1]
        }
        XCTAssertEqual(report.items.map(\.id), draft.assets.map(\.id))
        XCTAssertEqual(report.items.map(\.clipCount), [2, 0, 1, 0, 0, 0])
        XCTAssertEqual(report.items.map(\.measurement), measurements)
        XCTAssertEqual(report.items.map(\.measurement.issue), [.missing, nil, nil, .empty, .unknown, .unsafe])
        XCTAssertEqual(report.unresolvedOriginals, 4)
        XCTAssertEqual(report.unusedOriginals, 4)
        XCTAssertEqual(report.matchingOriginals().map(\.position), [2, 3, 4, 1, 5, 6])
        XCTAssertEqual(report.matchingOriginals(filter: .unverified).map(\.position), [4, 1, 5, 6])
        XCTAssertEqual(report.matchingOriginals(filter: .unused).map(\.position), [2, 4, 5, 6])
        XCTAssertEqual(report.matchingOriginals(order: .mostClips).map(\.position), [1, 3, 2, 4, 5, 6])
        XCTAssertEqual(report.matchingOriginals(" сцЕНА ", order: .name).map(\.position), [1, 2])
        XCTAssertEqual(report.matchingOriginals("сцена", filter: .unverified).map(\.position), [1])
        XCTAssertEqual(report.matchingOriginals("cafe").map(\.position), [3])
        XCTAssertEqual(report.matchingOriginals("2097152").map(\.position), [2, 3])
        XCTAssertEqual(report.matchingOriginals("2").map(\.position), [1])
        XCTAssertTrue(report.matchingOriginals("missing-file").isEmpty)
        XCTAssertEqual(observed, draft.assets.map(\.id))
        XCTAssertNil(report.payloadBytes)
        XCTAssertFalse(report.fitsFormat)
    }

    func testFreshInspectionMatchesOnlyWhenEachOriginalStillMatches() throws {
        let draft = project(2)
        func check(_ first: UInt64) throws -> BackupPreflight {
            try BackupPreflight.evaluate(project: draft, title: "Test") {
                .bytes($0.id == draft.assets[0].id ? first : 30 - first)
            }
        }
        let original = try check(10)
        let swapped = try check(20)
        XCTAssertTrue(original.fitsFormat && swapped.fitsFormat)
        XCTAssertEqual(original.archiveBytes, swapped.archiveBytes)
        XCTAssertEqual(original.payloadBytes, swapped.payloadBytes)
        XCTAssertNotEqual(original, swapped)
        XCTAssertEqual(original, try check(10))
    }

    func testPayloadBoundaryIncludesHeaderAndChecksumsOnlyInFinalSize() throws {
        let draft = project(2)
        let maximum: UInt64 = 4_294_967_296
        let first = draft.assets[0].id
        for size in [maximum - 1, maximum, .max] {
            let result = try BackupPreflight.evaluate(project: draft, title: "A / B") {
                .bytes($0.id == first ? size : 1)
            }
            XCTAssertEqual(result.matchingOriginals().first?.measurement.byteCount, size)
            XCTAssertEqual(result.matchingOriginals(String(size)).map(\.position), [1])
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
        XCTAssertEqual(excess.items.count, 2)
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
        XCTAssertEqual(unreadable.matchingOriginals(filter: .unverified).first?.measurement, .unknown)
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
            XCTAssertEqual(report.items.isEmpty, expected == nil)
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
        XCTAssertTrue(report.items.isEmpty)
        for unsafe in ["/\u{0301}hidden", "text\\\u{0301}hidden"] {
            draft.assets[0].filename = unsafe
            let rejected = try BackupPreflight.evaluate(project: draft, title: "Valid") { _ in
                XCTFail("A separator with a combining mark must not enter the file list")
                return .bytes(1)
            }
            XCTAssertTrue(rejected.items.isEmpty)
            XCTAssertEqual(rejected.issues, [.invalidProject])
        }
        let empty = try BackupPreflight.evaluate(project: Project(), title: "Empty") { _ in .unknown }
        XCTAssertTrue(empty.fitsFormat)
        XCTAssertTrue(empty.items.isEmpty)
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
