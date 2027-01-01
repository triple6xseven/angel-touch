import XCTest
import CoreGraphics

/// Actual mounted Photo Studio with a synthetic transparent PNG. The actor
/// receipt separately proves exact alpha and synchronous cached frame swaps.
/// These captures are settled UI checks, not physical-device frame pacing.
final class PhotoToolSwitchTests:XCTestCase {
    private func wait(_ message:String,timeout:TimeInterval=30,_ predicate:@escaping ()->Bool)->Bool {
        let condition=NSPredicate {_,_ in predicate()}
        let result=XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:condition,object:nil)],timeout:timeout)
        XCTAssertEqual(result,.completed,message)
        return result == .completed
    }

    private func sample(_ screenshot:XCUIScreenshot,point:CGPoint,screen:CGRect)->[Int]? {
        guard let image=screenshot.image.cgImage,screen.width>0,screen.height>0 else{return nil}
        let x=Int((point.x-screen.minX)*CGFloat(image.width)/screen.width)
        let y=Int((point.y-screen.minY)*CGFloat(image.height)/screen.height)
        guard x>=2,y>=2,x+2<image.width,y+2<image.height,
              let patch=image.cropping(to:CGRect(x:x-2,y:y-2,width:5,height:5)),
              let ctx=CGContext(data:nil,width:5,height:5,bitsPerComponent:8,bytesPerRow:20,
                 space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
              let data=ctx.data else{return nil}
        ctx.draw(patch,in:CGRect(x:0,y:0,width:5,height:5))
        let pixels=data.assumingMemoryBound(to:UInt8.self)
        return (0..<3).map{c in (0..<25).reduce(0){$0+Int(pixels[$1*4+c])}/25}
    }

    func testNativeTransparentPhotoToolSwitches() {
        continueAfterFailure=false
        XCUIDevice.shared.orientation = .portrait
        let app=XCUIApplication()
        app.launchArguments=["--angel-photo-switch-ui-test","-AppleLanguages","(en)","-AppleLocale","en_US"]
        app.launch()
        let stage=app.descendants(matching:.any)["photo.preview.stage"]
        let rail=app.scrollViews.containing(.button,identifier:"photo.tool.cutout").firstMatch
        guard wait("Transparent photo workspace never mounted",timeout:100,{stage.exists && rail.exists && stage.frame.width>100 && stage.frame.height>100}) else{return}
        let original=stage.frame
        var baseline:[Int]?
        for tool in ["cutout","retouch","markup","looks","adjust","crop","cutout"] {
            let button=app.buttons["photo.tool."+tool]
            for i in 0..<4 where !button.isHittable {
                if tool=="cutout" || tool=="retouch" || tool=="markup" {rail.swipeRight()} else if i<3 {rail.swipeLeft()}
            }
            guard wait("Tool not reachable: "+tool,{button.exists && button.isHittable}) else{return}
            button.tap()
            guard wait("Tool did not select: "+tool,{button.isSelected && stage.exists}) else{return}
            let screenshot=app.screenshot()
            let evidence=XCTAttachment(screenshot:screenshot);evidence.name="Transparent PNG · "+tool;evidence.lifetime = .keepAlways;add(evidence)
            if tool=="crop" {continue} // Crop intentionally uses its own shelf height.
            let frame=stage.frame
            XCTAssertEqual(frame.minX,original.minX,accuracy:1)
            XCTAssertEqual(frame.minY,original.minY,accuracy:1)
            XCTAssertEqual(frame.width,original.width,accuracy:1)
            XCTAssertEqual(frame.height,original.height,accuracy:1)
            // Fixture is 128×101; its bottom-left edge contains alpha-zero
            // pixels. This point is well inside that region, not at a seam.
            let w=min(max(1,frame.width-20),frame.height*128/101)
            let h=w*101/128
            let transparent=CGPoint(x:frame.midX-w*0.44,y:frame.midY+h*0.43)
            guard let current=sample(screenshot,point:transparent,screen:app.frame) else{XCTFail("Cannot read mounted alpha patch");return}
            if let baseline {
                XCTAssertTrue(zip(baseline,current).allSatisfy{abs($0.0-$0.1)<=15},"Transparent patch visibly changed at "+tool)
            } else {
                baseline=current
                if frame.height-h>24 {
                    let outside=CGPoint(x:transparent.x,y:frame.minY+6)
                    guard let margin=sample(screenshot,point:outside,screen:app.frame) else{XCTFail("Missing stage background sample");return}
                    XCTAssertTrue(zip(margin,current).allSatisfy{abs($0.0-$0.1)<=15},"Transparent PNG has a rectangular backing")
                }
            }
        }
    }
}
