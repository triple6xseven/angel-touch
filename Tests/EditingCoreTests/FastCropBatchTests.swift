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
        XCTAssertEqual(batch.scannedCount,3)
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
