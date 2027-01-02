// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class BackupPerformanceTests: XCTestCase {
    private func document() throws -> ProjectDocument {
        let assets = (0..<3).map {
            MediaAsset(filename: "asset-\($0).mov", kind: .video, durationTicks: 600)
        }
        let clips = (0..<512).map {
            Clip(assetID: assets[$0 % 2].id, sourceDurationTicks: 60, timelineStartTicks: Int64($0) * 60)
        }
        var doc = try ProjectDocument(legacy: Project(assets: assets, clips: clips))
        let first = doc.activeSequenceID
        for i in 1..<8 { _ = try doc.duplicate(first, title: "Alt \(i)") }
        try doc.select(first)
        return doc
    }

    func testMultiSequencePreflightVisitsAllClipsAndSharedOriginalsOnce() throws {
        let doc = try document()
        var ids = [UUID]()
        let report = try BackupPreflight.evaluate(document: doc, title: "Whole") { asset in
            ids.append(asset.id)
            return .bytes(4096)
        }
        XCTAssertEqual(ids, doc.assets.map(\.id))
        XCTAssertEqual(report.items.map(\.clipCount), [2048, 2048, 0])
        XCTAssertEqual(report.unusedOriginals, 1)
        XCTAssertEqual(report.payloadBytes, 3 * 4096)
        let manifest = try PortableDraftManifest(title: "Whole", document: doc,
            originals: doc.assets.map { .init(id: $0.id, byteCount: 4096) })
        let bytes = try manifest.encoded()
        XCTAssertTrue(report.fitsFormat)
        XCTAssertEqual(report.manifestBytes, bytes.count)
        XCTAssertEqual(report.archiveBytes, try manifest.archiveByteCount(manifestBytes: bytes.count))
        XCTAssertEqual(try PortableDraftManifest.decode(bytes), manifest)
    }

    func testDocumentManifestRejectsInvalidMappingAfterSingleDecodeValidation() throws {
        let doc = try document()
        let manifest = try PortableDraftManifest(title: "Whole", document: doc,
            originals: doc.assets.map { .init(id: $0.id, byteCount: 4096) })
        let base = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest.encoded()) as? [String: Any])
        var json = base
        var entries = json["originals"] as! [[String: Any]]
        entries.swapAt(0, 1); json["originals"] = entries
        XCTAssertThrowsError(try PortableDraftManifest.decode(JSONSerialization.data(withJSONObject: json))) {
            XCTAssertEqual($0 as? PortableDraftManifest.Issue, .invalidManifest)
        }
        json = base; entries = json["originals"] as! [[String: Any]]
        entries[0]["byteCount"] = 0; json["originals"] = entries
        XCTAssertThrowsError(try PortableDraftManifest.decode(JSONSerialization.data(withJSONObject: json))) {
            XCTAssertEqual($0 as? PortableDraftManifest.Issue, .invalidManifest)
        }
        XCTAssertThrowsError(try PortableDraftManifest.decode(Data())) {
            XCTAssertEqual($0 as? PortableDraftManifest.Issue, .tooLarge)
        }
        XCTAssertEqual(try PortableDraftManifest.decode(manifest.encoded()).document, doc)
    }
}
