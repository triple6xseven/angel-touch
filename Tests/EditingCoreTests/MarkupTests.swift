import Foundation
import XCTest
@testable import EditingCore

final class MarkupTests:XCTestCase {
    private func stroke(_ pts:[(Double,Double)],aspect:Double=2)->MarkupStroke {
        let points=pts.map{MarkupPoint(x:$0.0/400,y:$0.1/200)!}
        return MarkupStroke(kind:.ink,points:points,color:.pink,width:0.012)!
    }
    func testHoldRecognitionAndCounterexamples() throws {
        let line=stroke([(20,20),(70,21),(120,20)])
        XCTAssertEqual(line.straightened(aspect:2)?.kind,.line)
        XCTAssertEqual(line.kind,.ink)
        XCTAssertNil(stroke([(20,20),(70,37),(120,20)]).straightened(aspect:2))
        XCTAssertNil(stroke([(20,20),(120,20),(60,20)]).straightened(aspect:2))
        let circle=(0...32).map{i in
            let a=Double(i)*2*Double.pi/32
            return (200+45*cos(a),100+45*sin(a))
        }
        let rounded=try XCTUnwrap(stroke(circle).straightened(aspect:2))
        XCTAssertEqual(rounded.kind,.ellipse)
        XCTAssertEqual(rounded.points[1].x-rounded.points[0].x,0.225,accuracy:0.001)
        XCTAssertEqual(rounded.points[1].y-rounded.points[0].y,0.45,accuracy:0.001)
        XCTAssertNil(stroke(Array(circle.prefix(25))).straightened(aspect:2))
        let corners:[(Double,Double)]=[(100,50),(160,50),(160,110),(100,110),(100,50)]
        var square:[(Double,Double)]=[]
        for (a,b) in zip(corners,corners.dropFirst()) {
            for i in 0..<8 {let t=Double(i)/8;square.append((a.0+(b.0-a.0)*t,a.1+(b.1-a.1)*t))}
        }
        square.append(corners.last!)
        XCTAssertEqual(stroke(square).straightened(aspect:2)?.kind,.rectangle)
        let bow:[(Double,Double)]=[(100,50),(160,110),(100,110),(160,50),(100,50)]
        var crossed:[(Double,Double)]=[]
        for (a,b) in zip(bow,bow.dropFirst()) {for i in 0..<8 {let t=Double(i)/8;crossed.append((a.0+(b.0-a.0)*t,a.1+(b.1-a.1)*t))}}
        crossed.append(bow.last!)
        XCTAssertNil(stroke(crossed).straightened(aspect:2))
    }
    func testPerImageUndoAndBounds() throws {
        let line=stroke([(20,20),(70,21),(120,20)])
        var one=MarkupDocument(),two=MarkupDocument()
        XCTAssertTrue(one.add(line));XCTAssertTrue(two.add(line));one.undo()
        XCTAssertTrue(one.strokes.isEmpty);XCTAssertEqual(two.strokes,[line])
        one.redo();XCTAssertEqual(one.strokes,[line]);one.undo()
        XCTAssertTrue(one.add(line));XCTAssertFalse(one.canRedo)
        for _ in 1..<MarkupDocument.maximumStrokes {XCTAssertTrue(one.add(line))}
        XCTAssertFalse(one.add(line))
        XCTAssertNil(MarkupPoint(x:.nan,y:0))
        XCTAssertNil(MarkupStroke(kind:.rectangle,points:[line.points[0],line.points[0]],color:.red,width:0.01))
    }
    func testLandscapePhotoUsesPortraitSlackAndTallSourcePreserved() {
        let wide=StudioCropLayout.shelfHeight(width:414,height:730,sourceWidth:1600,sourceHeight:739)
        XCTAssertGreaterThanOrEqual(wide,330)
        XCTAssertGreaterThanOrEqual(730-wide,376*739/1600+72)
        let tall=StudioCropLayout.shelfHeight(width:414,height:730,sourceWidth:739,sourceHeight:1600)
        XCTAssertLessThanOrEqual(tall,206)
        let short=StudioCropLayout.shelfHeight(width:375,height:300,sourceWidth:1600,sourceHeight:739)
        XCTAssertLessThanOrEqual(short,186)
    }
}
