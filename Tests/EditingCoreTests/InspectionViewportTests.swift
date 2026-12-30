import Foundation
import XCTest
@testable import EditingCore

final class InspectionViewportTests: XCTestCase {
    func testOffCenterPinchAndTwoFingerPanPreserveAnchorAcrossRotation() throws {
        let landscape=CGSize(width:400,height:300)
        let canvas=CGSize(width:400,height:300)
        let start=InspectionViewport()
        let pinched=start.gesturing(view:landscape,canvas:canvas,from:CGPoint(x:300,y:120),
                                    to:CGPoint(x:300,y:120),magnification:2)
        XCTAssertEqual(pinched.zoom,2)
        XCTAssertEqual(pinched.centerX,0.625,accuracy:1e-10)
        XCTAssertEqual(pinched.centerY,0.45,accuracy:1e-10)
        let moved=pinched.gesturing(view:landscape,canvas:canvas,from:CGPoint(x:300,y:120),
                                    to:CGPoint(x:340,y:150),magnification:1)
        XCTAssertEqual(moved.centerX,0.575,accuracy:1e-10)
        XCTAssertEqual(moved.centerY,0.40,accuracy:1e-10)
        let portrait=CGSize(width:300,height:400)
        XCTAssertEqual(InspectionViewport.fittedSize(view:portrait,canvas:canvas),CGSize(width:300,height:225))
        let visible=moved.visibleCenter(view:portrait,canvas:canvas)
        XCTAssertEqual(visible.x,0.575,accuracy:1e-10)
        XCTAssertEqual(visible.y,4.0/9,accuracy:1e-10)
        XCTAssertEqual(moved.visibleCenter(view:landscape,canvas:canvas).y,0.40,accuracy:1e-10)
        XCTAssertEqual(moved.gesturing(view:portrait,canvas:canvas,from:.zero,to:.zero,magnification:0.1),InspectionViewport())
    }

    func testLetterboxAndBoundsAndInvalidInput() {
        let view=CGSize(width:320,height:400), canvas=CGSize(width:1920,height:1080)
        XCTAssertEqual(InspectionViewport.fittedSize(view:view,canvas:canvas),CGSize(width:320,height:180))
        let zoom=InspectionViewport(zoom:2,centerX:0.01,centerY:0.99)
        XCTAssertEqual(zoom.visibleCenter(view:view,canvas:canvas),CGPoint(x:0.25,y:0.5))
        let pan=zoom.gesturing(view:view,canvas:canvas,from:.zero,to:CGPoint(x:1000,y:-1000),magnification:100)
        XCTAssertEqual(pan.zoom,6)
        let center=pan.visibleCenter(view:view,canvas:canvas)
        XCTAssertEqual(center.x,1.0/12,accuracy:1e-10)
        XCTAssertEqual(center.y,1-400.0/2160,accuracy:1e-10)
        XCTAssertEqual(zoom.gesturing(view:.zero,canvas:canvas,from:.zero,to:.zero,magnification:3),zoom)
        XCTAssertEqual(zoom.gesturing(view:view,canvas:canvas,from:.zero,to:.zero,magnification:.nan),zoom)
        XCTAssertEqual(InspectionViewport(zoom:.nan,centerX:.infinity,centerY:.nan),InspectionViewport())
    }

    func testInspectionNeverChangesProjectOrExportClock() throws {
        let video=MediaAsset(filename:"test.mov",kind:.video,durationTicks:1200)
        let p=Project(assets:[video],clips:[Clip(assetID:video.id,sourceDurationTicks:1200)],canvasWidth:720,canvasHeight:1280)
        let encoded=try JSONEncoder().encode(p)
        let moved=InspectionViewport(zoom:4,centerX:0.3,centerY:0.6)
        XCTAssertNotEqual(moved,InspectionViewport())
        let restored=try JSONDecoder().decode(Project.self,from:encoded)
        XCTAssertEqual(restored,p)
        XCTAssertEqual(restored.canvasWidth,720)
        XCTAssertEqual(restored.canvasHeight,1280)
        XCTAssertEqual(restored.clips[0].timelineDurationTicks,1200)
    }
}
