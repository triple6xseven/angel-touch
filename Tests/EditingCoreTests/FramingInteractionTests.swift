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
    func testFramingAdmissionRejectsStaleWorkspaceCanvasAndOriginal() throws {
        let media=MediaAsset(filename:"source.mov",kind:.video,durationTicks:1800)
        let clip=Clip(assetID:media.id,sourceDurationTicks:600)
        let other=Clip(assetID:media.id,sourceDurationTicks:600,timelineStartTicks:600)
        let initial=Project(assets:[media],clips:[clip,other],canvasWidth:320,canvasHeight:180)
        let epoch=UUID()
        let context=FramingEditContext(clip:clip,asset:media,epoch:epoch,canvasWidth:320,canvasHeight:180)
        func admitted(_ project:Project,_ currentEpoch:UUID,_ selected:Clip?) -> Bool {
            context.matches(project:project,epoch:currentEpoch,selected:selected,requireSelection:true)
        }
        XCTAssertTrue(admitted(initial,epoch,clip))
        var canvas=initial;canvas.canvasWidth=1080;canvas.canvasHeight=1920
        XCTAssertFalse(admitted(canvas,epoch,clip))
        XCTAssertFalse(admitted(initial,UUID(),clip))
        var replaced=initial
        replaced.assets[0]=MediaAsset(id:media.id,filename:"replacement.mov",kind:.video,durationTicks:1800)
        XCTAssertFalse(admitted(replaced,epoch,clip))
        XCTAssertFalse(admitted(initial,epoch,other))
        XCTAssertTrue(context.matches(project:initial,epoch:epoch,selected:other,requireSelection:false))
        XCTAssertFalse(context.matches(project:canvas,epoch:epoch,selected:other,requireSelection:false))
        var unrelated=initial;unrelated.clips[1].timelineStartTicks=1200
        XCTAssertTrue(admitted(unrelated,epoch,clip))
        var changed=initial;changed.clips[0].sourceDurationTicks=300
        XCTAssertFalse(admitted(changed,epoch,changed.clips[0]))
        let audio=MediaAsset(id:media.id,filename:media.filename,kind:.audio,durationTicks:1800)
        var audioProject=initial;audioProject.assets=[audio]
        XCTAssertFalse(FramingEditContext(clip:clip,asset:audio,epoch:epoch,canvasWidth:320,canvasHeight:180)
            .matches(project:audioProject,epoch:epoch,selected:clip,requireSelection:true))
    }

}
