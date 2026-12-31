// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class FramingInteractionTests:XCTestCase {
    func testMotionRejectsOnlyDualLayout() throws {
        let single=try XCTUnwrap(ClipVisualLayout(primary:.full))
        let dual=try XCTUnwrap(ClipVisualLayout(primary:.full,webcam:.full))
        XCTAssertTrue(FramingInteraction.permits(layout:single,hasMotion:true))
        XCTAssertTrue(FramingInteraction.permits(layout:dual,hasMotion:false))
        XCTAssertFalse(FramingInteraction.permits(layout:dual,hasMotion:true))
        XCTAssertTrue(FramingInteraction.permits(layout:nil,hasMotion:true))
    }

    func testDirectResizeAndMoveUseOriginalGrid() throws {
        let size=try XCTUnwrap(EditingSize(width:1920,height:1080))
        let initial=try XCTUnwrap(UnitRegion(x:0.1,y:0.2,width:0.5,height:0.4))
        let proposal=try XCTUnwrap(UnitRegion(x:0.12821,y:0.2,width:0.6-0.12821,height:0.4))
        let resized=FramingInteraction.magnetized(from:initial,to:proposal,size:size)
        XCTAssertEqual(resized.x,246.0/1920,accuracy:1e-12)
        XCTAssertEqual(resized.x+resized.width,0.6,accuracy:1e-12)
        XCTAssertEqual(resized.y,initial.y)
        let moved=try XCTUnwrap(UnitRegion(x:0.23721,y:0.31241,width:0.5,height:0.4))
        let translated=FramingInteraction.magnetized(from:initial,to:moved,size:size)
        XCTAssertEqual(translated.x,455.0/1920,accuracy:1e-12)
        XCTAssertEqual(translated.width,initial.width,accuracy:1e-12)
        XCTAssertEqual(translated.height,initial.height,accuracy:1e-12)
        XCTAssertEqual(FramingInteraction.magnetized(from:initial,to:initial,size:size),initial)
    }

    func testTwoMovingEdgesSnapAgainstNewPairNotOldOpposite() throws {
        let size = try XCTUnwrap(EditingSize(width: 100, height: 100))
        let original = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let proposal = try XCTUnwrap(UnitRegion(x: 0.4, y: 0.4, width: 0.3, height: 0.3))
        let result = FramingInteraction.magnetized(from: original, to: proposal, size: size)
        XCTAssertEqual(result.x, 0.4, accuracy: 1e-12)
        XCTAssertEqual(result.y, 0.4, accuracy: 1e-12)
        XCTAssertEqual(result.width, 0.3, accuracy: 1e-12)
        XCTAssertEqual(result.height, 0.3, accuracy: 1e-12)
    }

    func testTinyLegacyRegionAndOppositeEdgeRemainValid() throws {
        let size=try XCTUnwrap(EditingSize(width:1920,height:1080))
        let tiny=try XCTUnwrap(UnitRegion(x:0.2,y:0.2,width:0.0001,height:0.3))
        XCTAssertEqual(FramingInteraction.magnetized(from:tiny,to:tiny,size:size),tiny)
        let full=UnitRegion.full
        let attempted=try XCTUnwrap(UnitRegion(x:0.99999,y:0,width:0.00001,height:1))
        let result=FramingInteraction.magnetized(from:full,to:attempted,size:size)
        XCTAssertEqual(result.width,1.0/1920,accuracy:1e-12)
        XCTAssertEqual(result.x+result.width,1,accuracy:1e-12)
    }
}
