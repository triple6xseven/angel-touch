// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class MediaIOProjectIndexTests:XCTestCase {
    func testRealDocumentsColdWarmOneEditAndTitleOnly() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        var ids:[String]=[]
        let encoder=JSONEncoder()
        for _ in 0..<100 {
            let id=UUID().uuidString;ids.append(id)
            try encoder.encode(Project()).write(to:root.appendingPathComponent("draft-"+id+".json"),options:.atomic)
        }
        let index=MediaIOProjectIndex(),g1=UUID()
        let cold=try await index.refresh(root:root,generation:g1)
        XCTAssertEqual(cold.rows.count,100);XCTAssertEqual(cold.documentDecodes,100);XCTAssertEqual(cold.generation,g1)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.rows,cold.rows)
        let asset=MediaAsset(filename:"owned.mov",kind:.video,durationTicks:1200)
        let edited=Project(assets:[asset],clips:[Clip(assetID:asset.id,sourceDurationTicks:600)])
        let changed=root.appendingPathComponent("draft-"+ids[0]+".json")
        try encoder.encode(edited).write(to:changed,options:.atomic)
        let one=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(one.documentDecodes,1);XCTAssertEqual(one.rows.first{$0.id==ids[0]}?.clipCount,1)
        XCTAssertEqual(one.rows.first{$0.id==ids[0]}?.durationTicks,600)
        try Data("Title B".utf8).write(to:changed.deletingPathExtension().appendingPathExtension("title"),options:.atomic)
        let title=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(title.documentDecodes,0);XCTAssertEqual(title.titleReads,1);XCTAssertEqual(title.rows.first{$0.id==ids[0]}?.title,"Title B")
        let titleWarm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(titleWarm.titleReads,0)
        try fm.removeItem(at:changed)
        let removed=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(removed.rows.count,99);XCTAssertEqual(removed.documentDecodes,0)
    }
    func testCorruptAndSymlinksDoNotBecomeValidRows() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let document=root.appendingPathComponent("project.json")
        try Data("bad".utf8).write(to:document)
        let alias=root.appendingPathComponent("draft-"+UUID().uuidString+".json")
        try fm.createSymbolicLink(at:alias,withDestinationURL:document)
        let index=MediaIOProjectIndex()
        let result=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(result.rows.count,1);XCTAssertNil(result.rows[0].clipCount)
        try JSONEncoder().encode(Project()).write(to:document,options:.atomic)
        let replaced=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(replaced.documentDecodes,1);XCTAssertEqual(replaced.rows.first?.clipCount,0)
    }
}
