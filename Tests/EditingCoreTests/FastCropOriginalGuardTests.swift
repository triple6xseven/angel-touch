import XCTest
@testable import EditingCore

final class FastCropOriginalGuardTests:XCTestCase {
    func testDefaultAndPreferenceDoesNotConstituteConsent() {
        XCTAssertEqual(FastCropOutputMode.read(nil),.copies)
        XCTAssertEqual(FastCropOutputMode.read("delete"),.copies)
        XCTAssertEqual(FastCropOutputMode.read("reversibleEdit"),.reversibleEdit)
    }

    func testExactIdentityAndCurrentCropRequired() {
        let rect=PixelRect(x:0,y:0,width:320,height:167)
        let a=FastCropOriginalGuard.Snapshot(assetID:"local-a",sha256:Data(repeating:1,count:32),width:320,height:180,crop:rect)
        XCTAssertTrue(FastCropOriginalGuard.admits(staged:a,current:a))
        for b in [
            FastCropOriginalGuard.Snapshot(assetID:"local-b",sha256:a.sha256,width:320,height:180,crop:rect),
            .init(assetID:"local-a",sha256:Data(repeating:2,count:32),width:320,height:180,crop:rect),
            .init(assetID:"local-a",sha256:a.sha256,width:320,height:181,crop:rect),
            .init(assetID:"local-a",sha256:a.sha256,width:320,height:180,crop:.init(x:0,y:1,width:320,height:167)),
            .init(assetID:"local-a",sha256:Data(),width:320,height:180,crop:rect)
        ] { XCTAssertFalse(FastCropOriginalGuard.admits(staged:a,current:b)) }
        let full=FastCropOriginalGuard.Snapshot(assetID:"local-a",sha256:a.sha256,width:320,height:180,crop:.init(x:0,y:0,width:320,height:180))
        XCTAssertFalse(FastCropOriginalGuard.admits(staged:full,current:full))
    }

    func testWriteBatchMustBeExplicitBoundedAndUnique() {
        XCTAssertTrue(FastCropOriginalGuard.validBatch(["a","b"]))
        XCTAssertFalse(FastCropOriginalGuard.validBatch(["a","a"]))
        XCTAssertFalse(FastCropOriginalGuard.validBatch([]))
        XCTAssertFalse(FastCropOriginalGuard.validBatch((0...6).map(String.init)))
    }
}
