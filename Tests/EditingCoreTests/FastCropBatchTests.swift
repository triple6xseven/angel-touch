import XCTest
@testable import EditingCore

final class FastCropBatchTests:XCTestCase {
    func testBoundedStagingAndSourcePreservation()throws {
        XCTAssertNil(FastCropBatch(count:0));XCTAssertNil(FastCropBatch(count:51))
        var batch=try XCTUnwrap(FastCropBatch(count:50))
        let first=batch.items[0].id
        XCTAssertFalse(batch.markStaged(first,bytes:FastCropBatch.maximumItemBytes+1))
        for item in batch.items.prefix(8) { XCTAssertTrue(batch.markStaged(item.id,bytes:FastCropBatch.maximumItemBytes)) }
        XCTAssertFalse(batch.markStaged(batch.items[8].id,bytes:1))
        XCTAssertEqual(batch.stagedBytes,FastCropBatch.maximumSourceBytes)
        XCTAssertFalse(batch.markCropped(first,rect:.init(x:0,y:0,width:100,height:100),width:100,height:100))
        XCTAssertTrue(batch.markCropped(first,rect:.init(x:0,y:0,width:100,height:86),width:100,height:100))
        XCTAssertEqual(batch.readyIDs,[first]);XCTAssertEqual(batch.scannedCount,1)
        XCTAssertTrue(batch.isValid())
    }

    func testResumeOnlyOwnedInputsAndNeverResaveUncertainCopies()throws {
        var batch=try XCTUnwrap(FastCropBatch(count:3))
        let a=batch.items[0].id,b=batch.items[1].id,c=batch.items[2].id
        XCTAssertTrue(batch.markStaged(a,bytes:100));XCTAssertTrue(batch.markStaged(b,bytes:200))
        XCTAssertTrue(batch.markCropped(a,rect:.init(x:0,y:0,width:80,height:70),width:80,height:80))
        XCTAssertTrue(batch.beginSaving([a]))
        let restored=try JSONDecoder().decode(FastCropBatch.self,from:JSONEncoder().encode(batch))
        XCTAssertEqual(restored,batch)
        batch.recoverInterruptedSave();batch.loseUnavailableProviders()
        XCTAssertEqual(batch.items[0].phase,.saveUnknown)
        XCTAssertEqual(batch.items[1].phase,.staged)
        XCTAssertEqual(batch.items[2].id,c);XCTAssertEqual(batch.items[2].phase,.failed)
        XCTAssertTrue(batch.readyIDs.isEmpty)
        XCTAssertFalse(batch.beginSaving([a]))
        XCTAssertTrue(batch.markNoBorder(b))
        XCTAssertEqual(batch.scannedCount,2)
    }

    func testFiftySelectedOnlySevenSuccessfullyCheckedAfterRelaunch() throws {
        var batch=try XCTUnwrap(FastCropBatch(count:50))
        for item in batch.items.prefix(7) { XCTAssertTrue(batch.markStaged(item.id,bytes:100)) }
        batch=try JSONDecoder().decode(FastCropBatch.self,from:JSONEncoder().encode(batch))
        batch.loseUnavailableProviders()
        for id in batch.stagedIDs { XCTAssertTrue(batch.markNoBorder(id)) }
        XCTAssertEqual(batch.scannedCount,7)
        XCTAssertEqual(batch.items.filter { $0.phase == .failed }.count,43)
    }

    func testReplacementOnlyUnownedFailedRowsPreservingVerifiedAndUncertain()throws {
        var batch=try XCTUnwrap(FastCropBatch(count:50))
        let ids=batch.items.map(\.id)
        for id in ids.prefix(8) { XCTAssertTrue(batch.markStaged(id,bytes:100)) }
        batch.loseUnavailableProviders()
        XCTAssertTrue(batch.markCropped(ids[0],rect:.init(x:0,y:0,width:80,height:70),width:80,height:80))
        XCTAssertTrue(batch.beginSaving([ids[0]]))
        XCTAssertNil(batch.replaceMissingSources(count:1))
        batch.recoverInterruptedSave()
        XCTAssertTrue(batch.markCropped(ids[1],rect:.init(x:0,y:0,width:80,height:70),width:80,height:80))
        for id in ids[2..<7] { XCTAssertTrue(batch.markNoBorder(id)) }
        XCTAssertNil(batch.replaceMissingSources(count:1))
        XCTAssertTrue(batch.markFailed(ids[7]))
        let before=batch
        XCTAssertEqual(batch.scannedCount,7)
        XCTAssertEqual(batch.resolvedCount,50)
        XCTAssertEqual(batch.failedCount,43)
        XCTAssertEqual(batch.reselectableIDs,Array(ids.dropFirst(8)))
        XCTAssertNil(batch.replaceMissingSources(count:0))
        XCTAssertNil(batch.replaceMissingSources(count:43))
        XCTAssertEqual(batch,before)
        let fresh=try XCTUnwrap(batch.replaceMissingSources(count:2))
        XCTAssertEqual(fresh.count,2)
        XCTAssertTrue(Set(ids).isDisjoint(with:Set(fresh)))
        XCTAssertEqual(batch.items.count,50)
        XCTAssertEqual(Array(batch.items.prefix(8)),Array(before.items.prefix(8)))
        XCTAssertEqual(batch.awaitingIDs,fresh)
        XCTAssertEqual(batch.stagedBytes,before.stagedBytes)
        XCTAssertEqual(batch.readyIDs,[ids[1]])
        XCTAssertEqual(batch.failedCount,41)
        XCTAssertEqual(batch.resolvedCount,48)
        XCTAssertEqual(batch.scannedCount,7)
        XCTAssertFalse(batch.markStaged(ids[8],bytes:1))
        XCTAssertFalse(batch.beginSaving([ids[0]]))
        XCTAssertNil(batch.replaceMissingSources(count:1))
        XCTAssertTrue(batch.markStaged(fresh[0],bytes:99))
        XCTAssertTrue(batch.markCropped(fresh[0],rect:.init(x:0,y:0,width:80,height:70),width:80,height:80))
        XCTAssertTrue(batch.markFailed(fresh[1]))
        XCTAssertEqual(batch.scannedCount,8)
        XCTAssertEqual(batch.failedCount,42)
        XCTAssertEqual(batch.readyIDs,[ids[1],fresh[0]])
        XCTAssertEqual(batch.resolvedCount,50)
        XCTAssertEqual(try JSONDecoder().decode(FastCropBatch.self,from:JSONEncoder().encode(batch)),batch)
    }

    func testMovedOwnedInputsAreRecoveredBeforeProviderLoss() throws {
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:folder) }
        var batch=try XCTUnwrap(FastCropBatch(count:5))
        let ids=batch.items.map(\.id)
        func source(_ index:Int)->URL { folder.appendingPathComponent(ids[index].uuidString+".source") }
        let bytes=Data([1,2,3,4,5])
        // Exact committed destination, as after a process exit between the
        // atomic rename and journal write. A pending scratch is not evidence.
        try bytes.write(to:source(0))
        try bytes.write(to:source(1).appendingPathExtension("pending"))
        try Data().write(to:source(2))
        try FileManager.default.createSymbolicLink(at:source(3),withDestinationURL:source(0))
        try FileManager.default.createDirectory(at:source(4),withIntermediateDirectories:false)
        // Recreate the previous restore ordering first: it loses all five.
        var old=batch;old.loseUnavailableProviders()
        XCTAssertEqual(old.reselectableIDs.count,5)
        // The new path recovers only the complete owned destination.
        try batch.recoverMovedSources(in:folder)
        batch.loseUnavailableProviders()
        XCTAssertEqual(batch.stagedIDs,[ids[0]])
        XCTAssertEqual(batch.stagedBytes,Int64(bytes.count))
        XCTAssertEqual(batch.reselectableIDs,Array(ids.dropFirst()))
        XCTAssertEqual(batch.scannedCount,0)
        XCTAssertEqual(try Data(contentsOf:source(0)),bytes)
        let snapshot=batch
        try batch.recoverMovedSources(in:folder)
        XCTAssertEqual(batch,snapshot)
    }

    func testReviewNavigationSkipsUnownedAndSavingWithoutWrap() throws {
        var batch=try XCTUnwrap(FastCropBatch(count:7))
        let ids=batch.items.map(\.id)
        for id in [ids[0],ids[2],ids[3],ids[4],ids[6]] { XCTAssertTrue(batch.markStaged(id,bytes:100)) }
        XCTAssertTrue(batch.markCropped(ids[0],rect:.init(x:0,y:0,width:40,height:30),width:40,height:40))
        XCTAssertTrue(batch.markNoBorder(ids[2]))
        XCTAssertTrue(batch.markFailed(ids[3]))
        XCTAssertTrue(batch.markCropped(ids[4],rect:.init(x:0,y:0,width:40,height:30),width:40,height:40))
        XCTAssertTrue(batch.beginSaving([ids[4]]))
        XCTAssertTrue(batch.markFailed(ids[5]))
        XCTAssertEqual(batch.reviewableIDs,[ids[0],ids[2],ids[3],ids[6]])
        XCTAssertEqual(batch.reviewNeighbor(of:ids[0],direction:1),ids[2])
        XCTAssertEqual(batch.reviewNeighbor(of:ids[3],direction:1),ids[6])
        XCTAssertEqual(batch.reviewNeighbor(of:ids[6],direction:-1),ids[3])
        XCTAssertNil(batch.reviewNeighbor(of:ids[0],direction:-1))
        XCTAssertNil(batch.reviewNeighbor(of:ids[6],direction:1))
        XCTAssertNil(batch.reviewNeighbor(of:ids[1],direction:1))
        XCTAssertNil(batch.reviewNeighbor(of:ids[2],direction:0))
        XCTAssertNil(batch.reviewNeighbor(of:ids[2],direction:Int.max))
        batch.recoverInterruptedSave()
        XCTAssertEqual(batch.reviewableIDs,[ids[0],ids[2],ids[3],ids[4],ids[6]])
    }

    func testExactCopySelectionAndInterruptedSubset() throws {
        var batch=try XCTUnwrap(FastCropBatch(count:4))
        let ids=batch.items.map(\.id)
        for id in ids.prefix(3) {
            XCTAssertTrue(batch.markStaged(id,bytes:100))
            XCTAssertTrue(batch.markCropped(id,rect:.init(x:0,y:0,width:40,height:30),width:40,height:40))
        }
        XCTAssertNil(FastCropCopyAdmission(expected:batch,ids:[]))
        XCTAssertNil(FastCropCopyAdmission(expected:batch,ids:[ids[0],ids[0]]))
        XCTAssertNil(FastCropCopyAdmission(expected:batch,ids:[ids[2],ids[0]]))
        XCTAssertNil(FastCropCopyAdmission(expected:batch,ids:[ids[3]]))
        let approval=try XCTUnwrap(FastCropCopyAdmission(expected:batch,ids:[ids[0],ids[2]]))
        let before=batch
        var changed=batch;XCTAssertTrue(changed.markFailed(ids[3]))
        XCTAssertNil(approval.admittedBatch(current:changed),"permission wait cannot enlarge or change approval")
        var admitted=try XCTUnwrap(approval.admittedBatch(current:batch))
        XCTAssertEqual(batch,before)
        XCTAssertEqual(admitted.readyIDs,[ids[1]])
        XCTAssertEqual(admitted.items[0].phase,.saving);XCTAssertEqual(admitted.items[2].phase,.saving)
        XCTAssertNil(FastCropCopyAdmission(expected:admitted,ids:[ids[1]]))
        XCTAssertFalse(admitted.finishSaving([ids[0]],success:true))
        admitted.recoverInterruptedSave()
        XCTAssertEqual(admitted.readyIDs,[ids[1]])
        XCTAssertEqual(admitted.items[0].phase,.saveUnknown);XCTAssertEqual(admitted.items[2].phase,.saveUnknown)
        XCTAssertNil(approval.admittedBatch(current:admitted))
        let later=try XCTUnwrap(FastCropCopyAdmission(expected:admitted,ids:[ids[1]]))
        var selected=try XCTUnwrap(later.admittedBatch(current:admitted))
        XCTAssertTrue(selected.finishSaving([ids[1]],success:true))
        XCTAssertTrue(selected.readyIDs.isEmpty)
    }

    func testSavingOnlyValidCropsAndAtomicTransition()throws {
        var batch=try XCTUnwrap(FastCropBatch(count:2));let a=batch.items[0].id,b=batch.items[1].id
        XCTAssertTrue(batch.markStaged(a,bytes:100));XCTAssertTrue(batch.markStaged(b,bytes:100))
        XCTAssertTrue(batch.markNoBorder(b))
        XCTAssertFalse(batch.beginSaving([a,b]))
        XCTAssertTrue(batch.markCropped(a,rect:.init(x:2,y:0,width:8,height:10),width:10,height:10))
        XCTAssertFalse(batch.beginSaving([a,b]))
        XCTAssertTrue(batch.beginSaving([a]))
        XCTAssertFalse(batch.finishSaving([b],success:true))
        XCTAssertTrue(batch.finishSaving([a],success:false));XCTAssertEqual(batch.readyIDs,[a])
        XCTAssertTrue(batch.beginSaving([a]));XCTAssertTrue(batch.finishSaving([a],success:true))
        XCTAssertTrue(batch.readyIDs.isEmpty)
    }
}
