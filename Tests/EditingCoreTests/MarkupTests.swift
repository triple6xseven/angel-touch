import Foundation
import XCTest
@testable import EditingCore

final class MarkupTests:XCTestCase {
    private func stroke(_ pts:[(Double,Double)],aspect:Double=2)->MarkupStroke {
        let points=pts.map{MarkupPoint(x:$0.0/400,y:$0.1/200)!}
        return MarkupStroke(kind:.ink,points:points,color:.pink,width:0.012)!
    }
    func testPendingMarkupUsesExactOrderedPrefixWithoutDoublePaint() {
        let a=stroke([(20,20),(90,20)])
        let b=stroke([(20,50),(90,50)])
        let current=[a,b,a]
        XCTAssertEqual(MarkupDocument.unpaintedSuffix(rendered:[],current:current,compatibleBase:true),current)
        XCTAssertEqual(MarkupDocument.unpaintedSuffix(rendered:[a],current:current,compatibleBase:true),[b,a])
        XCTAssertEqual(MarkupDocument.unpaintedSuffix(rendered:[a,b],current:current,compatibleBase:true),[a])
        XCTAssertEqual(MarkupDocument.unpaintedSuffix(rendered:current,current:current,compatibleBase:true),[])
        XCTAssertNil(MarkupDocument.unpaintedSuffix(rendered:[b],current:current,compatibleBase:true))
        XCTAssertNil(MarkupDocument.unpaintedSuffix(rendered:current,current:[a,b],compatibleBase:true))
        XCTAssertNil(MarkupDocument.unpaintedSuffix(rendered:[a],current:current,compatibleBase:false))
        XCTAssertNil(MarkupDocument.unpaintedSuffix(rendered:[],current:Array(repeating:a,count:129),compatibleBase:true))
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
    func testCropShelfDoesNotShrinkWhenPhotoRotates() {
        for (width,height) in [(375.0,670.0),(414,730),(375,300),(320,240)] {
            let wide=StudioCropLayout.shelfHeight(width:width,height:height,sourceWidth:1600,sourceHeight:739)
            let tall=StudioCropLayout.shelfHeight(width:width,height:height,sourceWidth:739,sourceHeight:1600)
            XCTAssertEqual(wide,tall)
            XCTAssertLessThanOrEqual(wide,354)
            XCTAssertGreaterThanOrEqual(height-wide,height*0.48-0.01)
            if height>=650 { XCTAssertGreaterThanOrEqual(wide,330) }
            else { XCTAssertLessThanOrEqual(wide,height*0.52+0.01) }
        }
    }
    func testCropRotationAndStrokeUndoKeepSourceCoordinates() throws {
        let mark=stroke([(100,70),(140,70),(180,70)])
        let region=try XCTUnwrap(UnitRegion(x:0.125,y:0,width:0.875,height:0.9))
        var doc=MarkupDocument();XCTAssertTrue(doc.add(mark));let saved=doc
        doc.setCrop(region);doc.rotate(by:1)
        XCTAssertEqual(doc.strokes,[mark]);XCTAssertTrue(doc.hasEdits)
        XCTAssertEqual(doc.cropRect(width:400,height:200),PixelRect(x:50,y:0,width:350,height:180))
        doc.undo();XCTAssertEqual(doc.quarterTurns,0);XCTAssertEqual(doc.crop,region)
        doc.undo();XCTAssertTrue(doc.sameOutput(as:saved));XCTAssertTrue(doc.canRedo)
        doc.redo();XCTAssertEqual(doc.crop,region);doc.redo();XCTAssertEqual(doc.quarterTurns,1)
        doc.undo();doc.setCrop(nil);XCTAssertFalse(doc.canRedo);XCTAssertTrue(doc.sameOutput(as:saved))
        var cropOnly=MarkupDocument();cropOnly.setCrop(region);XCTAssertTrue(cropOnly.hasEdits);XCTAssertTrue(cropOnly.canUndo)
        cropOnly.undo();XCTAssertFalse(cropOnly.hasEdits);cropOnly.redo();XCTAssertTrue(cropOnly.hasEdits)
    }

    func testViewportInverseAndCardinalSnap() throws {
        let geometry=try XCTUnwrap(MarkupCropGeometry(source:EditingSize(width:500,height:300)!,rect:PixelRect(x:100,y:40,width:300,height:120)))
        let center=try XCTUnwrap(geometry.sourcePoint(x:0.5,y:0.5));XCTAssertEqual(center.x,0.5,accuracy:1e-10);XCTAssertEqual(center.y,1.0/3,accuracy:1e-10)
        var view=MarkupViewport();view.zoom(by:2);view.pan(dx:0.1,dy:-0.1);view.rotate(by:88 * .pi / 180);view.snapCardinal()
        XCTAssertEqual(view.snappedQuarterTurns,1);XCTAssertEqual(view.angle,.pi/2,accuracy:1e-10)
        // Image 300×120, center after pan is (600,320). A local point right
        // of center moves down after a clockwise quarter-turn and 2x zoom.
        let local=try XCTUnwrap(view.localPoint(screenX:600,screenY:470,viewportWidth:1000,viewportHeight:800,imageWidth:300,imageHeight:120))
        XCTAssertEqual(local.x,0.75,accuracy:1e-10);XCTAssertEqual(local.y,0.5,accuracy:1e-10)
        let source=try XCTUnwrap(geometry.sourcePoint(x:local.x,y:local.y));XCTAssertEqual(source.x,0.65,accuracy:1e-10)
        var notNear=MarkupViewport();notNear.rotate(by:80 * .pi / 180);let angle=notNear.angle;notNear.snapCardinal();XCTAssertEqual(notNear.angle,angle);XCTAssertNil(notNear.snappedQuarterTurns)
        XCTAssertEqual(MarkupOutputMode.read(nil),.copies);XCTAssertEqual(MarkupOutputMode.read("garbage"),.copies)
    }
}
