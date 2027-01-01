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
    func testOverBudgetDocumentKeepsIndependentUserTitleAndCanRecover() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-overbudget-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let id=UUID().uuidString,document=root.appendingPathComponent("draft-"+id+".json")
        let title=document.deletingPathExtension().appendingPathExtension("title")
        // Sparse 64 MiB + 1 byte: the document must not be allocated or decoded.
        // Its independently valid, user-entered title is still safe to display.
        XCTAssertTrue(fm.createFile(atPath:document.path,contents:nil))
        let writer=try FileHandle(forWritingTo:document)
        try writer.truncate(atOffset:64*1024*1024+1);try writer.close()
        try Data("Keep my edit".utf8).write(to:title,options:.atomic)
        let index=MediaIOProjectIndex(),cold=try await index.refresh(root:root,generation:UUID())
        let row=try XCTUnwrap(cold.rows.first{$0.id==id})
        XCTAssertEqual(cold.documentDecodes,0);XCTAssertEqual(cold.titleReads,1)
        XCTAssertEqual(row.title,"Keep my edit");XCTAssertNil(row.clipCount);XCTAssertNil(row.coverAsset)
        XCTAssertEqual(try document.resourceValues(forKeys:[.fileSizeKey]).fileSize,64*1024*1024+1)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.titleReads,0);XCTAssertEqual(warm.rows,cold.rows)
        try Data("Updated title".utf8).write(to:title,options:.atomic)
        let renamed=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(renamed.documentDecodes,0);XCTAssertEqual(renamed.titleReads,1)
        XCTAssertEqual(renamed.rows.first{$0.id==id}?.title,"Updated title")
        // Recovery is never blocked by a negative cache of the failed read.
        try JSONEncoder().encode(Project()).write(to:document,options:.atomic)
        let recovered=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(recovered.documentDecodes,1);XCTAssertEqual(recovered.titleReads,0)
        XCTAssertEqual(recovered.rows.first{$0.id==id}?.title,"Updated title")
        XCTAssertEqual(recovered.rows.first{$0.id==id}?.clipCount,0)
    }

    func testSummaryNamesHaveByteBudgetWithoutChangingCanonicalProject() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-budget-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let encoder=JSONEncoder(),decoder=JSONDecoder()
        let names=[String(repeating:"x",count:1020)+".mov",
                   String(repeating:"x",count:1021)+".mov",
                   String(repeating:"é",count:512)+".mov",
                   String(repeating:"z",count:1024*1024)+".mov"]
        var fixtures:[(String,URL,Project,Data)]=[]
        for name in names {
            let id=UUID().uuidString,asset=MediaAsset(filename:name,kind:.video,durationTicks:1200)
            let project=Project(assets:[asset],clips:[Clip(assetID:asset.id,sourceDurationTicks:600)])
            // The canonical schema accepts these strings; index-only omissions
            // must not change the document, time, or project validity.
            try project.validate()
            let data=try encoder.encode(project),url=root.appendingPathComponent("draft-"+id+".json")
            try data.write(to:url,options:.atomic);fixtures.append((id,url,project,data))
        }
        let index=MediaIOProjectIndex()
        let cold=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(cold.documentDecodes,4);XCTAssertEqual(cold.rows.count,4)
        for (i,fixture) in fixtures.enumerated() {
            let row=try XCTUnwrap(cold.rows.first{$0.id==fixture.0})
            XCTAssertEqual(row.clipCount,1);XCTAssertEqual(row.durationTicks,600)
            if i==0 {
                XCTAssertEqual(row.fallbackTitle,String(repeating:"x",count:1020))
                XCTAssertEqual(row.coverAsset?.filename,names[i]);XCTAssertEqual(row.coverTick,0)
            } else {
                XCTAssertNil(row.fallbackTitle);XCTAssertNil(row.coverAsset);XCTAssertNil(row.coverTick)
            }
            let bytes=try Data(contentsOf:fixture.1)
            XCTAssertEqual(bytes,fixture.3);XCTAssertEqual(try decoder.decode(Project.self,from:bytes),fixture.2)
        }
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.rows,cold.rows)
        // Explicit user title remains separately cached even when the fallback and cover are omitted.
        let title=fixtures[3].1.deletingPathExtension().appendingPathExtension("title")
        try Data("Owned title".utf8).write(to:title,options:.atomic)
        let changed=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(changed.documentDecodes,0);XCTAssertEqual(changed.titleReads,1)
        XCTAssertEqual(changed.rows.first{$0.id==fixtures[3].0}?.title,"Owned title")
    }

    func testSummaryPassPreservesCoverOrderDurationAndReverseTick() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-cover-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let sound=MediaAsset(filename:"sound.m4a",kind:.audio,durationTicks:2400)
        let low=MediaAsset(filename:"low.mov",kind:.video,durationTicks:1200)
        let high=MediaAsset(filename:"high.mov",kind:.video,durationTicks:1200)
        let clips=[
            Clip(assetID:low.id,sourceDurationTicks:500,timelineStartTicks:2000,track:0),
            Clip(assetID:low.id,sourceDurationTicks:600,timelineStartTicks:100,track:1),
            Clip(assetID:sound.id,sourceDurationTicks:1200,track:0),
            Clip(assetID:high.id,sourceStartTicks:40,sourceDurationTicks:600,timelineStartTicks:100,track:2,reversed:true)
        ]
        let projects=[Project(assets:[sound,low,high],clips:clips),
                      Project(assets:[sound,low,high],clips:Array(clips.reversed())),
                      Project(assets:[sound],clips:[clips[2]]),Project()]
        var ids:[String]=[]
        for project in projects {
            let id=UUID().uuidString;ids.append(id)
            try JSONEncoder().encode(project).write(to:root.appendingPathComponent("draft-"+id+".json"),options:.atomic)
        }
        let index=MediaIOProjectIndex(),cold=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(cold.documentDecodes,4);XCTAssertEqual(cold.rows.count,4)
        for id in ids.prefix(2) {
            let row=try XCTUnwrap(cold.rows.first{$0.id==id})
            XCTAssertEqual(row.fallbackTitle,"sound")
            XCTAssertEqual(row.coverAsset?.id,high.id);XCTAssertEqual(row.coverTick,639)
            XCTAssertEqual(row.durationTicks,2500);XCTAssertEqual(row.clipCount,4)
        }
        let audio=try XCTUnwrap(cold.rows.first{$0.id==ids[2]})
        XCTAssertNil(audio.coverAsset);XCTAssertNil(audio.coverTick);XCTAssertEqual(audio.durationTicks,1200)
        let empty=try XCTUnwrap(cold.rows.first{$0.id==ids[3]})
        XCTAssertNil(empty.coverAsset);XCTAssertEqual(empty.durationTicks,0)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.rows,cold.rows)
    }

    func testCompleteSnapshotCacheCapacityCliff() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-capacity-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let data=try JSONEncoder().encode(Project())
        func id(_ i:Int)->String {String(format:"00000000-0000-0000-0000-%012d",i)}
        func url(_ i:Int)->URL {root.appendingPathComponent("draft-"+id(i)+".json")}
        for i in 0..<512 {
            try data.write(to:url(i),options:.atomic)
            try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(10000+i))],ofItemAtPath:url(i).path)
        }
        let index=MediaIOProjectIndex(),cold=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(cold.rows.count,512);XCTAssertEqual(cold.documentDecodes,512)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.rows,cold.rows)
        // The newest UUID is last lexically. A complete snapshot must retain
        // all 513 rows even though its cache has room for only 512.
        try data.write(to:url(512),options:.atomic)
        try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:10512)],ofItemAtPath:url(512).path)
        let over=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(over.rows.count,513);XCTAssertEqual(over.documentDecodes,1)
        XCTAssertEqual(over.rows.first?.id,id(512))
        let repeatWarm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(repeatWarm.documentDecodes,1);XCTAssertEqual(repeatWarm.rows,over.rows)
        let title=url(512).deletingPathExtension().appendingPathExtension("title")
        try Data("Newest title".utf8).write(to:title,options:.atomic)
        let titled=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(titled.rows.count,513);XCTAssertEqual(titled.documentDecodes,1)
        XCTAssertEqual(titled.titleReads,1);XCTAssertEqual(titled.rows.first?.title,"Newest title")
        XCTAssertEqual(titled.rows.map(\.id),over.rows.map(\.id))
    }

    func testRecentPageAvoidsColdDecodesWithoutHidingOlderTitles() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-recent-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let data=try JSONEncoder().encode(Project())
        func id(_ i:Int)->String {String(format:"00000000-0000-0000-0000-%012d",i)}
        func url(_ i:Int)->URL {root.appendingPathComponent("draft-"+id(i)+".json")}
        for i in 0..<513 {
            try data.write(to:url(i),options:.atomic)
            // Deterministic equal-timestamp pair within the recent page.
            try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(10000+min(i,511)))],ofItemAtPath:url(i).path)
        }
        try Data("Older searchable title".utf8).write(to:url(0).deletingPathExtension().appendingPathExtension("title"),options:.atomic)
        try Data("Newest title".utf8).write(to:url(512).deletingPathExtension().appendingPathExtension("title"),options:.atomic)
        let index=MediaIOProjectIndex(),generation=UUID()
        let first=try await index.recent(root:root,generation:generation,limit:24)
        XCTAssertEqual(first.snapshot.generation,generation)
        XCTAssertEqual(first.admittedCount,513);XCTAssertFalse(first.isComplete)
        XCTAssertEqual(first.snapshot.rows.count,24);XCTAssertEqual(first.snapshot.documentDecodes,24)
        XCTAssertEqual(first.snapshot.titleReads,1)
        XCTAssertEqual(first.snapshot.rows.prefix(2).map(\.id),[id(511),id(512)])
        XCTAssertFalse(first.snapshot.rows.contains{$0.title=="Older searchable title"})
        let warm=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(warm.snapshot.documentDecodes,0);XCTAssertEqual(warm.snapshot.titleReads,0)
        XCTAssertEqual(warm.snapshot.rows,first.snapshot.rows)
        let full=try await index.refresh(root:root,generation:generation)
        XCTAssertEqual(full.rows.count,513);XCTAssertEqual(full.documentDecodes,489)
        XCTAssertEqual(full.titleReads,1);XCTAssertTrue(full.rows.contains{$0.title=="Older searchable title"})
        XCTAssertEqual(Array(full.rows.prefix(24)),first.snapshot.rows)
        // The complete cache has 512 entries; a recent request must not
        // discard all nonselected cached summaries. Only the previously
        // uncached newest entry is decoded on this first-page request.
        let again=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(again.snapshot.documentDecodes,1)
        let after=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(after.documentDecodes,1);XCTAssertEqual(after.rows,full.rows)
        // Rehydrate the page once after the complete-cache eviction. Then
        // a title-only modification must not re-decode any selected document.
        let rehydrated=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(rehydrated.snapshot.documentDecodes,1)
        try Data("Revised newest".utf8).write(to:url(512).deletingPathExtension().appendingPathExtension("title"),options:.atomic)
        let edited=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(edited.snapshot.documentDecodes,0)
        XCTAssertEqual(edited.snapshot.titleReads,1);XCTAssertEqual(edited.snapshot.rows.first{$0.id==id(512)}?.title,"Revised newest")
        do {_=try await index.recent(root:root,generation:UUID(),limit:0);XCTFail("zero page limit accepted")}catch MediaIOIssue.limit{}
        do {_=try await index.recent(root:root,generation:UUID(),limit:129);XCTFail("oversized page accepted")}catch MediaIOIssue.limit{}
    }

    func testRecentSmallWorkspaceAndOversizeTitle() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-recent-small-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let before=try await MediaIOProjectIndex().recent(root:root,generation:UUID())
        XCTAssertTrue(before.isComplete);XCTAssertEqual(before.admittedCount,0)
        let document=root.appendingPathComponent("project.json"),title=root.appendingPathComponent("project.title")
        try Data([0]).write(to:document);let handle=try FileHandle(forWritingTo:document)
        try handle.truncate(atOffset:64*1024*1024+1);try handle.close()
        try Data("Still visible".utf8).write(to:title)
        let index=MediaIOProjectIndex(),page=try await index.recent(root:root,generation:UUID())
        XCTAssertTrue(page.isComplete);XCTAssertEqual(page.admittedCount,1)
        XCTAssertEqual(page.snapshot.documentDecodes,0);XCTAssertEqual(page.snapshot.rows.first?.title,"Still visible")
        XCTAssertNil(page.snapshot.rows.first?.clipCount)
        try JSONEncoder().encode(Project()).write(to:document,options:.atomic)
        let recovered=try await index.recent(root:root,generation:UUID())
        XCTAssertTrue(recovered.isComplete);XCTAssertEqual(recovered.snapshot.documentDecodes,1)
        XCTAssertEqual(recovered.snapshot.rows.first?.clipCount,0)
    }

    func testRecentPageReordersAfterSaveAndPreservesGlobalArchive() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-recent-mutate-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        func id(_ i:Int)->String {String(format:"00000000-0000-0000-0000-%012d",i)}
        func url(_ i:Int)->URL {root.appendingPathComponent("draft-"+id(i)+".json")}
        let encoder=JSONEncoder(),empty=try encoder.encode(Project())
        let asset=MediaAsset(filename:"AAA Archive.mov",kind:.video,durationTicks:1200)
        let archive=Project(assets:[asset],clips:(0..<7).map {
            Clip(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:Int64($0)*600)
        })
        try archive.validate()
        let archiveBytes=try encoder.encode(archive)
        for i in 0..<26 {
            try (i==0 ? archiveBytes:empty).write(to:url(i),options:.atomic)
            try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(10000+i))],ofItemAtPath:url(i).path)
        }
        let index=MediaIOProjectIndex(),oldGeneration=UUID()
        let first=try await index.recent(root:root,generation:oldGeneration,limit:24)
        XCTAssertEqual(first.snapshot.documentDecodes,24)
        XCTAssertEqual(first.admittedCount,26);XCTAssertFalse(first.isComplete)
        XCTAssertFalse(first.snapshot.rows.contains{$0.id==id(0)})
        let full=try await index.refresh(root:root,generation:oldGeneration)
        XCTAssertEqual(full.documentDecodes,2);XCTAssertEqual(full.rows.count,26)
        let oldest=try XCTUnwrap(full.rows.first{$0.id==id(0)})
        XCTAssertEqual(oldest.fallbackTitle,"AAA Archive");XCTAssertEqual(oldest.clipCount,7)
        XCTAssertEqual(full.rows.max{($0.clipCount ?? -1)<($1.clipCount ?? -1)}?.id,id(0))
        XCTAssertEqual(oldest.durationTicks,4200)
        // Save an older project, preserving its actual canonical contents.
        try archiveBytes.write(to:url(0),options:.atomic)
        try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:11000)],ofItemAtPath:url(0).path)
        let newGeneration=UUID(),saved=try await index.recent(root:root,generation:newGeneration,limit:24)
        XCTAssertEqual(saved.snapshot.generation,newGeneration)
        XCTAssertEqual(saved.snapshot.documentDecodes,1);XCTAssertEqual(saved.snapshot.rows.first?.id,id(0))
        XCTAssertEqual(saved.snapshot.rows.first?.clipCount,7)
        XCTAssertEqual(first.snapshot.generation,oldGeneration)
        XCTAssertFalse(first.snapshot.rows.contains{$0.id==id(0)})
        let title=url(0).deletingPathExtension().appendingPathExtension("title")
        try Data("Archive A".utf8).write(to:title,options:.atomic)
        let named=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(named.snapshot.documentDecodes,0);XCTAssertEqual(named.snapshot.titleReads,1)
        XCTAssertEqual(named.snapshot.rows.first?.title,"Archive A")
        // Equal-size atomic replacement with the same mtime must invalidate the
        // independently stamped title; mtime/length alone are insufficient.
        let oldDate=try XCTUnwrap(try title.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate)
        try Data("Archive B".utf8).write(to:title,options:.atomic)
        try fm.setAttributes([.modificationDate:oldDate],ofItemAtPath:title.path)
        let renamed=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(renamed.snapshot.documentDecodes,0);XCTAssertEqual(renamed.snapshot.titleReads,1)
        XCTAssertEqual(renamed.snapshot.rows.first?.title,"Archive B")
        XCTAssertEqual(try Data(contentsOf:url(0)),archiveBytes)
        try fm.removeItem(at:url(0)) // orphan title must not reappear as a project
        let removed=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(removed.admittedCount,25);XCTAssertEqual(removed.snapshot.documentDecodes,0)
        XCTAssertFalse(removed.snapshot.rows.contains{$0.id==id(0)})
        XCTAssertEqual(removed.snapshot.rows.first?.id,id(25))
    }

    func testRecentPageRootIsolationAndPrecancelledRequest() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-recent-roots-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let a=root.appendingPathComponent("A"),b=root.appendingPathComponent("B")
        let bytes=try JSONEncoder().encode(Project()),date=Date(timeIntervalSince1970:10000)
        for (dir,title) in [(a,"Root A"),(b,"Root B")] {
            try fm.createDirectory(at:dir,withIntermediateDirectories:false)
            let doc=dir.appendingPathComponent("project.json"),name=dir.appendingPathComponent("project.title")
            try bytes.write(to:doc,options:.atomic);try Data(title.utf8).write(to:name,options:.atomic)
            try fm.setAttributes([.modificationDate:date],ofItemAtPath:doc.path)
            try fm.setAttributes([.modificationDate:date],ofItemAtPath:name.path)
        }
        let index=MediaIOProjectIndex(),ga=UUID(),gb=UUID()
        let pa=try await index.recent(root:a,generation:ga)
        XCTAssertTrue(pa.isComplete);XCTAssertEqual(pa.snapshot.rows.first?.title,"Root A")
        let canceled=Task { () throws -> MediaIORecentProjectPage in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.recent(root:b,generation:gb)
        }
        do {_=try await canceled.value;XCTFail("cancelled request returned a page")}
        catch is CancellationError {}
        let warmA=try await index.recent(root:a,generation:ga)
        XCTAssertEqual(warmA.snapshot.documentDecodes,0);XCTAssertEqual(warmA.snapshot.titleReads,0)
        let pb=try await index.recent(root:b,generation:gb)
        XCTAssertTrue(pb.isComplete);XCTAssertEqual(pb.snapshot.generation,gb)
        XCTAssertEqual(pb.snapshot.documentDecodes,1);XCTAssertEqual(pb.snapshot.titleReads,1)
        XCTAssertEqual(pb.snapshot.rows.first?.id,"legacy");XCTAssertEqual(pb.snapshot.rows.first?.title,"Root B")
        let back=try await index.recent(root:a,generation:UUID())
        XCTAssertEqual(back.snapshot.documentDecodes,0);XCTAssertEqual(back.snapshot.titleReads,0)
        XCTAssertEqual(back.snapshot.rows,pa.snapshot.rows)
        XCTAssertEqual(pa.snapshot.generation,ga);XCTAssertEqual(pa.snapshot.rows.first?.title,"Root A")
        // Distinct generation tokens and immutable pages enable the host to
        // discard stale results; this does not assert that the host does so.
    }

    func testRecentPageRepresentativeMetadataTiming() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-measured-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let count=160,limit=24,clipsPerProject=120,assetsPerProject=4,cuesPerAsset=80
        let encoder=JSONEncoder()
        var bytes=0
        for p in 0..<count {
            let assets=(0..<assetsPerProject).map { a in
                MediaAsset(filename:"source-\(p)-\(a).mov",kind:.video,durationTicks:60_000,
                    captionCues:(0..<cuesPerAsset).map { c in
                        CaptionCue(startTicks:Int64(c)*600,durationTicks:480,text:"Authored diagnostic caption \(p)-\(a)-\(c)")
                    })
            }
            let clips=(0..<clipsPerProject).map { c in
                Clip(assetID:assets[c%assets.count].id,sourceStartTicks:Int64(c%60)*600,
                     sourceDurationTicks:600,timelineStartTicks:Int64(c)*600)
            }
            let project=Project(assets:assets,clips:clips)
            try project.validate()
            let data=try encoder.encode(project)
            let id=String(format:"00000000-0000-0000-0000-%012d",p)
            let url=root.appendingPathComponent("draft-"+id+".json")
            try data.write(to:url,options:.atomic);bytes+=data.count
            try fm.setAttributes([.modificationDate:Date(timeIntervalSince1970:Double(10000+p))],ofItemAtPath:url.path)
        }
        // Alternate order across fresh actor caches on the same documents.
        // Filesystem caches stay uncontrolled: "cold" means index cache only.
        // Report timings instead of treating noisy runner speed as a gate.
        var recentMS:[Double]=[],fullMS:[Double]=[],warmMS:[Double]=[]
        for trial in 0..<5 {
            var page:MediaIORecentProjectPage?,all:MediaIOProjectSnapshot?
            for firstPage in trial.isMultiple(of:2) ? [true,false]:[false,true] {
                let index=MediaIOProjectIndex(),start=ProcessInfo.processInfo.systemUptime
                if firstPage {
                    let result=try await index.recent(root:root,generation:UUID(),limit:limit)
                    recentMS.append((ProcessInfo.processInfo.systemUptime-start)*1000)
                    XCTAssertEqual(result.admittedCount,count);XCTAssertFalse(result.isComplete)
                    XCTAssertEqual(result.snapshot.documentDecodes,limit);page=result
                    let warmStart=ProcessInfo.processInfo.systemUptime
                    let warm=try await index.recent(root:root,generation:UUID(),limit:limit)
                    warmMS.append((ProcessInfo.processInfo.systemUptime-warmStart)*1000)
                    XCTAssertEqual(warm.snapshot.documentDecodes,0);XCTAssertEqual(warm.snapshot.rows,result.snapshot.rows)
                } else {
                    let result=try await index.refresh(root:root,generation:UUID())
                    fullMS.append((ProcessInfo.processInfo.systemUptime-start)*1000)
                    XCTAssertEqual(result.documentDecodes,count);all=result
                }
            }
            let recent=try XCTUnwrap(page),full=try XCTUnwrap(all)
            XCTAssertEqual(full.rows.count,count)
            XCTAssertEqual(recent.snapshot.rows,Array(full.rows.prefix(limit)))
            XCTAssertTrue(full.rows.allSatisfy{$0.clipCount==clipsPerProject && $0.coverAsset?.captionCues==nil})
            XCTAssertTrue(full.rows.allSatisfy { row in
                guard let input=row.footprintInputs else{return false}
                return input.mediaReferences.count==assetsPerProject && input.mediaReferences.allSatisfy{$0.captionCues==nil}
            })
        }
        print("MEDIA_INDEX_FIRST_PAGE_TIMING_V1 documents=\(count) bytes=\(bytes) clips_per_document=\(clipsPerProject) captions_per_document=\(assetsPerProject*cuesPerAsset) cold_recent_ms=\(recentMS) cold_full_ms=\(fullMS) warm_recent_ms=\(warmMS) index_cache_only=true")
    }

    func testFootprintInputsAreCompleteBoundedAndCached() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-footprint-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let video=MediaAsset(filename:"same.mov",kind:.video,durationTicks:1200,
                             captionCues:[CaptionCue(startTicks:0,durationTicks:300,text:"Do not retain")])
        let audio=MediaAsset(filename:"same.mov",kind:.audio,durationTicks:1200)
        let unused=MediaAsset(filename:"unused.png",kind:.image,durationTicks:600)
        let rich=Project(assets:[video,audio,unused],clips:[
            Clip(assetID:video.id,sourceDurationTicks:600),
            Clip(assetID:video.id,sourceDurationTicks:600,timelineStartTicks:600)
        ])
        func inventory(_ count:Int,nameBytes:Int)->Project {
            Project(assets:(0..<count).map{_ in
                MediaAsset(filename:String(repeating:"a",count:nameBytes),kind:.video,durationTicks:600)
            })
        }
        let projects=[rich,Project(),inventory(32,nameBytes:128),inventory(33,nameBytes:1),
                      inventory(5,nameBytes:820),inventory(1,nameBytes:1025)]
        let encoder=JSONEncoder()
        var fixtures:[(String,URL,Data)]=[]
        for project in projects {
            try project.validate()
            let id=UUID().uuidString,url=root.appendingPathComponent("draft-"+id+".json")
            let bytes=try encoder.encode(project)
            try bytes.write(to:url,options:.atomic)
            fixtures.append((id,url,bytes))
        }
        let invalid=root.appendingPathComponent("project.json")
        try Data("invalid".utf8).write(to:invalid)
        let index=MediaIOProjectIndex(),cold=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(cold.rows.count,7);XCTAssertEqual(cold.documentDecodes,7)
        for (i,fixture) in fixtures.enumerated() {
            let row=try XCTUnwrap(cold.rows.first{$0.id==fixture.0})
            XCTAssertEqual(row.clipCount,projects[i].clips.count)
            if i<3 {
                let input=try XCTUnwrap(row.footprintInputs)
                XCTAssertEqual(input.documentBytes,Int64(fixture.2.count))
                XCTAssertEqual(input.mediaReferences.map(\.id),projects[i].assets.map(\.id))
                XCTAssertEqual(input.mediaReferences.map(\.filename),projects[i].assets.map(\.filename))
                XCTAssertTrue(input.mediaReferences.allSatisfy{$0.captionCues==nil})
            } else {XCTAssertNil(row.footprintInputs)}
            XCTAssertEqual(try Data(contentsOf:fixture.1),fixture.2)
        }
        XCTAssertNil(cold.rows.first{$0.id=="legacy"}?.footprintInputs)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0);XCTAssertEqual(warm.rows,cold.rows)
        // Replacing an over-budget inventory with an empty valid document
        // recovers exact inputs without touching unrelated titles or rows.
        let replacement=try encoder.encode(Project())
        try replacement.write(to:fixtures[3].1,options:.atomic)
        let fixed=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(fixed.documentDecodes,1)
        let input=try XCTUnwrap(fixed.rows.first{$0.id==fixtures[3].0}?.footprintInputs)
        XCTAssertEqual(input.documentBytes,Int64(replacement.count));XCTAssertTrue(input.mediaReferences.isEmpty)
        let page=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertTrue(page.isComplete);XCTAssertEqual(page.snapshot.documentDecodes,0)
        XCTAssertEqual(page.snapshot.rows,fixed.rows)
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
    func testDirectEntryBudgetIncludesIgnoredAndHiddenEntriesWithoutDescending() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-bound-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let document=root.appendingPathComponent("project.json")
        try JSONEncoder().encode(Project()).write(to:document,options:.atomic)
        let nested=root.appendingPathComponent("nested",isDirectory:true)
        try fm.createDirectory(at:nested,withIntermediateDirectories:false)
        // Nested draft-like files must never be discovered or counted.
        for _ in 0..<4 {
            try Data().write(to:nested.appendingPathComponent("draft-"+UUID().uuidString+".json"))
        }
        // Exactly 8192 direct entries: document + folder + 8190 ignored names.
        for i in 0..<8190 {
            try Data().write(to:root.appendingPathComponent(i==0 ? ".ignored-hidden" : "ignored-"+String(i)))
        }
        let index=MediaIOProjectIndex()
        let atLimit=try await index.recent(root:root,generation:UUID())
        XCTAssertEqual(atLimit.admittedCount,1)
        XCTAssertEqual(atLimit.snapshot.documentDecodes,1)
        XCTAssertEqual(atLimit.snapshot.rows.map(\.id),["legacy"])
        let extra=root.appendingPathComponent(".over-limit")
        try Data().write(to:extra)
        do {
            _=try await index.refresh(root:root,generation:UUID())
            XCTFail("8193 direct entries accepted")
        } catch MediaIOIssue.limit {}
        try fm.removeItem(at:extra)
        let recovered=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(recovered.rows,atLimit.snapshot.rows)
        XCTAssertEqual(recovered.documentDecodes,0)
    }

    func testSubjectMatteCatalogIsIncludedOnceButNeverBecomesProjectCover() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-matte-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let original=MediaAsset(filename:"foreground.mov",kind:.video,durationTicks:2400)
        let alpha=MediaAsset(filename:"coverage.mov",kind:.subjectMatte,durationTicks:1200)
        let matte=try XCTUnwrap(SubjectMatte(assetID:alpha.id,sourceStartTicks:300,sourceDurationTicks:1200))
        let clip=Clip(assetID:original.id,sourceStartTicks:300,sourceDurationTicks:600,subjectMatte:matte)
        let project=Project(assets:[original,alpha],clips:[clip])
        var document=try ProjectDocument(legacy:project)
        let first=document.activeSequenceID
        let second=try document.create(title:"Empty",canvasWidth:1080,canvasHeight:1920)
        let url=root.appendingPathComponent("project.json")
        try JSONEncoder().encode(document).write(to:url,options:.atomic)
        let index=MediaIOProjectIndex()
        let empty=try await index.refresh(root:root,generation:UUID())
        let emptyRow=try XCTUnwrap(empty.rows.first)
        XCTAssertEqual(document.activeSequenceID,second)
        XCTAssertEqual(emptyRow.clipCount,1)
        XCTAssertNil(emptyRow.coverAsset)
        XCTAssertEqual(emptyRow.footprintInputs?.mediaReferences.map(\.id),[original.id,alpha.id])
        try document.select(first)
        let bytes=try JSONEncoder().encode(document)
        try bytes.write(to:url,options:.atomic)
        let active=try await index.refresh(root:root,generation:UUID())
        let row=try XCTUnwrap(active.rows.first)
        XCTAssertEqual(active.documentDecodes,1)
        XCTAssertEqual(row.clipCount,1)
        XCTAssertEqual(row.coverAsset?.id,original.id)
        XCTAssertEqual(row.coverTick,300)
        XCTAssertEqual(row.footprintInputs?.documentBytes,Int64(bytes.count))
        XCTAssertEqual(row.footprintInputs?.mediaReferences.map(\.id),[original.id,alpha.id])
        XCTAssertEqual(try Data(contentsOf:url),bytes)
    }

    func testMultiSequenceDocumentIndexMatchesHostAndInvalidatesActiveSequence() async throws {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("angel-index-sequences-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false);defer{try? fm.removeItem(at:root)}
        let first=MediaAsset(filename:"First.mov",kind:.video,durationTicks:2400)
        let second=MediaAsset(filename:"Second.mov",kind:.video,durationTicks:2400)
        let initial=Project(assets:[first,second],clips:[
            Clip(assetID:first.id,sourceStartTicks:120,sourceDurationTicks:600,timelineStartTicks:0),
            Clip(assetID:first.id,sourceStartTicks:900,sourceDurationTicks:300,timelineStartTicks:600)])
        var document=try ProjectDocument(legacy:initial)
        let original=document.activeSequenceID
        let alternate=try document.create(title:"Alt",canvasWidth:1920,canvasHeight:1080)
        var active=document.activeProject
        active.clips=[Clip(assetID:second.id,sourceStartTicks:300,sourceDurationTicks:600,timelineStartTicks:120)]
        try document.commitActive(active,expectedSequenceID:alternate)
        let id=UUID().uuidString,url=root.appendingPathComponent("draft-"+id+".json")
        let bytes=try JSONEncoder().encode(document)
        // This is a new document envelope, not a legacy Project encoded twice.
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,from:bytes))
        try bytes.write(to:url,options:.atomic)
        let index=MediaIOProjectIndex()
        let cold=try await index.recent(root:root,generation:UUID(),limit:24)
        XCTAssertEqual(cold.snapshot.documentDecodes,1)
        let row=try XCTUnwrap(cold.snapshot.rows.first)
        XCTAssertEqual(row.id,id)
        XCTAssertEqual(row.clipCount,3,"BASELINE_SEQUENCE_DOCUMENT_UNREADABLE")
        XCTAssertEqual(row.durationTicks,720)
        XCTAssertEqual(row.coverAsset?.id,second.id)
        XCTAssertEqual(row.coverTick,300)
        XCTAssertEqual(row.fallbackTitle,"First")
        XCTAssertEqual(row.footprintInputs?.documentBytes,Int64(bytes.count))
        XCTAssertEqual(row.footprintInputs?.mediaReferences.map(\.id),[first.id,second.id])
        XCTAssertEqual(try Data(contentsOf:url),bytes)
        let warm=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(warm.documentDecodes,0)
        XCTAssertEqual(warm.rows,cold.snapshot.rows)
        try document.select(original)
        let switchedBytes=try JSONEncoder().encode(document)
        try switchedBytes.write(to:url,options:.atomic)
        let switched=try await index.refresh(root:root,generation:UUID())
        XCTAssertEqual(switched.documentDecodes,1)
        let switchedRow=try XCTUnwrap(switched.rows.first)
        XCTAssertEqual(switchedRow.clipCount,3)
        XCTAssertEqual(switchedRow.durationTicks,900)
        XCTAssertEqual(switchedRow.coverAsset?.id,first.id)
        XCTAssertEqual(switchedRow.coverTick,120)
        XCTAssertEqual(switchedRow.footprintInputs?.mediaReferences.map(\.id),[first.id,second.id])
        XCTAssertEqual(try Data(contentsOf:url),switchedBytes)
        var bad=try XCTUnwrap(JSONSerialization.jsonObject(with:switchedBytes) as? [String:Any])
        bad["documentVersion"]=999
        try JSONSerialization.data(withJSONObject:bad).write(to:url,options:.atomic)
        let invalid=try await index.refresh(root:root,generation:UUID())
        let invalidRow=try XCTUnwrap(invalid.rows.first)
        XCTAssertNil(invalidRow.clipCount)
        XCTAssertNil(invalidRow.coverAsset)
        XCTAssertNil(invalidRow.footprintInputs)
    }

}
