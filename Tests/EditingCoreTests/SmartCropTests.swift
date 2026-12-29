import XCTest
@testable import EditingCore

final class SmartCropTests: XCTestCase {
    private typealias Color = (UInt8, UInt8, UInt8, UInt8)
    private let black: Color = (0,0,0,255)
    private let white: Color = (255,255,255,255)
    private let content: Color = (79,122,167,255)
    private func image(_ w: Int, _ h: Int, pad: Int = 0, _ pixel: (Int, Int) -> Color) -> [UInt8] {
        let rowLength = w * 4, stride = rowLength + pad
        var output = Array(repeating: UInt8(179), count: stride * (h - 1) + rowLength)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * stride + x * 4, (r,g,b,a) = pixel(x,y)
                output[i] = r; output[i+1] = g; output[i+2] = b; output[i+3] = a
            }
        }
        return output
    }
    private func topBars(_ n: Int, width: Int = 24, height: Int = 18) -> SmartCropResult {
        SmartCrop.detect(rgba: image(width,height) { _,y in y < n ? black : content }, width: width, height: height)
    }
    func testOnePixelAndAsymmetricSidesWithPaddedRows() {
        let pixels = image(32,24,pad:7) { x,y in
            if y < 1 { return black }
            if y >= 20 { return white }
            if x < 3 { return white }
            if x >= 30 { return black }
            return content
        }
        let result = SmartCrop.detect(rgba: pixels, width: 32, height: 24, bytesPerRow: 135)
        XCTAssertEqual(result.rect, PixelRect(x: 3, y: 1, width: 27, height: 19))
        XCTAssertTrue(result.didCrop)
        XCTAssertGreaterThan(result.confidence, 0.6)
    }
    func testTransparentMatteWithHiddenColorIsRecognized() {
        let pixels = image(30,18) { x,_ in x < 4 ? (255,210,39,0) : content }
        XCTAssertEqual(SmartCrop.detect(rgba: pixels,width:30,height:18).rect, PixelRect(x:4,y:0,width:26,height:18))
    }
    func testBlankDarkWhiteOrTransparentIsNotAnEmptyCrop() {
        let colors: [Color] = [black,white,(0,0,0,0),(9,9,9,255)]
        for color in colors {
            let r = SmartCrop.detect(rgba: image(20,18){_,_ in color}, width:20, height:18)
            XCTAssertEqual(r.rect,PixelRect(x:0,y:0,width:20,height:18))
            XCTAssertEqual(r.reason,.noReliableBorder)
        }
    }
    func testDarkGradientDoesNotBecomeMatte() {
        let pixels = image(24,18) { _,y in
            let v = UInt8(y * 3); return (v,v,v,255)
        }
        XCTAssertFalse(SmartCrop.detect(rgba: pixels,width:24,height:18).didCrop)
    }
    func testDoesNotTrimInteriorBlackStripeOrHighContrastMark() {
        let pixels = image(32,24) { x,y in
            if x == 15 && y == 1 { return white }
            return y < 3 || y == 10 ? black : content
        }
        XCTAssertFalse(SmartCrop.detect(rgba: pixels,width:32,height:24).didCrop)
    }
    func testSlightCompressionCorruptionAllowedButBrightOutlierProtected() {
        let pixels = image(256,24) { x,y in
            if y == 0 && x == 128 { return (19,17,14,255) }
            return y < 2 ? black : content
        }
        XCTAssertEqual(SmartCrop.detect(rgba: pixels,width:256,height:24).rect,PixelRect(x:0,y:2,width:256,height:22))
        let protected = image(256,24) { x,y in
            if y == 0 && x == 190 { return (250,250,250,255) }
            return y < 2 ? black : content
        }
        XCTAssertFalse(SmartCrop.detect(rgba:protected,width:256,height:24).didCrop)
    }
    func testThickAndSparseTransitionsRefused() {
        XCTAssertFalse(topBars(8).didCrop)
        let pixels = image(24,18) { x,y in y < 2 || x < 22 ? black : content }
        XCTAssertFalse(SmartCrop.detect(rgba:pixels,width:24,height:18).didCrop)
    }
    func testMalformedDimensionsStrideOrStorageRejected() {
        let cases = [(0,2,8),(2,-2,8),(1,Int.max,Int.max),(Int.max,Int.max,16),(2,2,7),(2,2,-1),(2,2,9)]
        for (w,h,stride) in cases {
            let r = SmartCrop.detect(rgba:[UInt8](repeating:0,count:16),width:w,height:h,bytesPerRow:stride)
            XCTAssertEqual(r.reason,.invalidInput); XCTAssertNil(r.rect)
        }
    }
    func testVideoUsesUnionAndAbstainsForTooFewOrMixedDimensions() {
        let a = topBars(1), b = topBars(2), c = topBars(4)
        XCTAssertEqual(SmartCrop.consensus([a,b,c]).rect, PixelRect(x:0,y:1,width:24,height:17))
        XCTAssertEqual(SmartCrop.consensus([a,b,c,topBars(0)]).reason,.noReliableBorder)
        XCTAssertEqual(SmartCrop.consensus([a,b]).reason,.noReliableBorder)
        XCTAssertEqual(SmartCrop.consensus([a,b,topBars(2,width:16)]).reason,.invalidInput)
        XCTAssertEqual(SmartCrop.consensus([]).reason,.invalidInput)
    }
}


extension SmartCropTests {
    func testBottomOnlyScreenshotBorderDownToOnePixel() {
        for depth in [1,2,7] {
            let pixels=image(32,24) { _,y in y >= 24-depth ? black : content }
            let result=SmartCrop.detect(rgba:pixels,width:32,height:24)
            XCTAssertEqual(result.rect,PixelRect(x:0,y:0,width:32,height:24-depth))
            XCTAssertTrue(result.didCrop)
        }
    }
    func testColoredMatteIsOptInAndConservative() {
        let matte:Color=(59,80,120,255), middle:Color=(220,138,29,255)
        let pixels=image(320,180){_,y in y>=167 ? matte:middle}
        XCTAssertFalse(SmartCrop.detect(rgba:pixels,width:320,height:180).didCrop)
        XCTAssertEqual(SmartCrop.detect(rgba:pixels,width:320,height:180,allowColoredBorders:true).rect,PixelRect(x:0,y:0,width:320,height:167))
        let flat=image(100,80){_,_ in matte}
        XCTAssertFalse(SmartCrop.detect(rgba:flat,width:100,height:80,allowColoredBorders:true).didCrop)
        let edge=image(100,80){x,y in y>=67 && !(x==50 && y==78) ? matte:middle}
        // A contrasting pixel within the proposed band must remain visible.
        let cropped=SmartCrop.detect(rgba:edge,width:100,height:80,allowColoredBorders:true)
        XCTAssertGreaterThanOrEqual(cropped.rect!.y+cropped.rect!.height,79)
    }
}
