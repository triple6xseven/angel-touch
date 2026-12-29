import Foundation
import XCTest
@testable import EditingCore

final class LensEffectGeometryTests: XCTestCase {
    func testLensGeometryBoundedAndSymmetricForOrientation() throws {
        for amount in stride(from:0.0,through:1.0,by:0.01) {
            let a = try XCTUnwrap(LensEffectGeometry(width:1920,height:1080,amount:amount))
            let b = try XCTUnwrap(LensEffectGeometry(width:1080,height:1920,amount:amount))
            XCTAssertEqual(a,b)
            XCTAssertTrue((0...32).contains(a.blurRadius))
            XCTAssertTrue((0...0.82).contains(a.vignetteOpacity))
        }
        let zero = try XCTUnwrap(LensEffectGeometry(width:320,height:180,amount:0))
        XCTAssertEqual(zero.blurRadius,0)
        XCTAssertEqual(zero.vignetteOpacity,0)
        let full = try XCTUnwrap(LensEffectGeometry(width:320,height:180,amount:1))
        XCTAssertEqual(full.blurRadius,11.7,accuracy:1e-12)
        XCTAssertLessThan(full.focusInner,full.focusOuter)
        XCTAssertLessThan(full.focusOuter,0.5)
        XCTAssertNil(LensEffectGeometry(width:.infinity,height:100,amount:1))
        XCTAssertNil(LensEffectGeometry(width:100,height:0,amount:1))
        XCTAssertNil(LensEffectGeometry(width:100,height:100,amount:.nan))
    }

    func testEffectsUseExistingKeyframesAndStackRoundtrip() throws {
        let curve = try XCTUnwrap(EffectKeyframeCurve(points:[.init(position:0,value:0),.init(position:333,value:100),.init(position:1000,value:0)]))
        let vignette = try XCTUnwrap(TimedPictureEffect(style:.lensVignette,intensityPercent:80,envelope:.keyframes,
                                                       sourceStart:0,sourceDuration:1800,keyframeCurve:curve))
        let tilt = try XCTUnwrap(TimedPictureEffect(style:.tiltShift,intensityPercent:100,envelope:.steady,sourceStart:0,sourceDuration:1800))
        let asset = MediaAsset(filename:"lens.png",kind:.image,durationTicks:1800)
        let clip = Clip(assetID:asset.id,sourceDurationTicks:1800)
        var p = Project(assets:[asset],clips:[clip])
        try p.setPictureEffects(clipID:clip.id,effects:[vignette,tilt])
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
        let map = try XCTUnwrap(p.clips[0].timeMap)
        XCTAssertEqual(vignette.amount(clock:map,elapsedTimelineTicks:0),0)
        XCTAssertEqual(vignette.amount(clock:map,elapsedTimelineTicks:599.4),0.8,accuracy:1e-12)
        XCTAssertEqual(tilt.amount(clock:map,elapsedTimelineTicks:599),1)
        XCTAssertFalse(TimedPictureEffect.acceptsStack([tilt,tilt]))
    }
}
