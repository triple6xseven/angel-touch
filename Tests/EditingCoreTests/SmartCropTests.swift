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

extension SmartCropTests {
    /// A vertical outer frame can hide horizontal matte edges until it has
    /// been removed. Transposing the raster must not change the answer.
    func testNestedMatteWithVerticalCornersAndTransposedHorizontalCorners() {
        let w=160, h=120
        let outer:Color=(13,16,19,255), inner:Color=(224,220,218,255), picture:Color=(85,130,180,255)
        func pixel(_ x:Int,_ y:Int)->Color {
            if x<12 || x>=w-8 {return outer}
            if y<7 || y>=h-11 {return inner}
            return picture
        }
        let source=image(w,h,pad:7,pixel)
        let expected=PixelRect(x:12,y:7,width:140,height:102)
        XCTAssertEqual(SmartCrop.detect(rgba:source,width:w,height:h,bytesPerRow:4*w+7,allowColoredBorders:true).rect,expected)
        let transposed=image(h,w){x,y in pixel(y,x)}
        XCTAssertEqual(SmartCrop.detect(rgba:transposed,width:h,height:w,allowColoredBorders:true).rect,
                       PixelRect(x:7,y:12,width:102,height:140))
    }

    func testMixedFrameRetainsUnexpectedContentInInnerBoundary() {
        let w=160,h=120
        let outer:Color=(0,0,0,255),inner:Color=(255,255,255,255),picture:Color=(80,120,165,255)
        let source=image(w,h){x,y in
            if x<12 || x>=w-8 {return outer}
            if y==3 && x==70 {return picture}
            if y<7 || y>=h-11 {return inner}
            return picture
        }
        let r=SmartCrop.detect(rgba:source,width:w,height:h,allowColoredBorders:true)
        XCTAssertEqual(r.rect,PixelRect(x:12,y:0,width:140,height:109))
    }
}

extension SmartCropTests {
    func testNestedMatteMatrixAcrossOrientationAndPadding() {
        let w=173,h=119
        let outer: [Color]=[(0,0,0,255),(255,255,255,255),(50,70,100,255),(0,0,0,0)]
        let inner: [Color]=[(0,0,0,255),(255,255,255,255),(220,174,90,255),(0,0,0,0)]
        let picture:Color=(115,20,155,255)
        // Different tones with sufficient separation; one-pixel and
        // asymmetric cuts, both corner ownership orders, flipped source.
        let pairs = [(0,1),(1,0),(2,3),(3,2),(2,1),(3,0)]
        for (i,j) in pairs {
            for left in [1,9] {for top in [1,6] {for verticalOuter in [false,true] {
                let right=4,bottom=3
                func px(_ x:Int,_ y:Int)->Color {
                    let v=x<left || x>=w-right, t=y<top || y>=h-bottom
                    if verticalOuter {return v ? outer[i] : t ? inner[j] : picture}
                    return t ? outer[i] : v ? inner[j] : picture
                }
                let expected=PixelRect(x:left,y:top,width:w-left-right,height:h-top-bottom)
                let raster=image(w,h,pad:5,px)
                XCTAssertEqual(SmartCrop.detect(rgba:raster,width:w,height:h,bytesPerRow:4*w+5,allowColoredBorders:true).rect,expected)
                let flipped=image(w,h){x,y in px(w-1-x,h-1-y)}
                XCTAssertEqual(SmartCrop.detect(rgba:flipped,width:w,height:h,allowColoredBorders:true).rect,
                               PixelRect(x:right,y:bottom,width:expected.width,height:expected.height))
            }}}
        }
    }
    func testIdenticalRowsCannotHideOneMeaningfulPixel() {
        let p=image(256,32){x,y in y<8 && !(x==63 && y==5) ? black:content}
        XCTAssertFalse(SmartCrop.detect(rgba:p,width:256,height:32).didCrop)
    }
}

extension SmartCropTests {
    /// A large top screenshot matte can be almost pure black while the
    /// adjacent photo is dim, not high contrast. Model narrow JPEG ringing
    /// and a sharp broad transition without using a private source photo.
    func testThickDarkScreenshotHeaderWithDimContent() {
        let w=300,h=510,depth=136
        let pixels=image(w,h) {x,y in
            if y<depth {
                if y==0 && x<10 {return (17,15,12,255)}
                return (UInt8((x+y)%5),0,0,255)
            }
            if y==depth {return x<15 ? (29,25,24,255) : (14,12,11,255)}
            return x<190 ? (34,30,28,255) : (8,8,8,255)
        }
        let r=SmartCrop.detect(rgba:pixels,width:w,height:h,allowColoredBorders:true)
        XCTAssertEqual(r.rect,PixelRect(x:0,y:depth,width:w,height:h-depth))
        // Preserve the first hard deviation, even if a real bright object
        // intrudes into the matte before the broad boundary.
        let protected=image(w,h) {x,y in
            if y==depth-12 && x==40 {return white}
            if y<depth {return black}
            return x<190 ? (34,30,28,255) : (8,8,8,255)
        }
        XCTAssertFalse(SmartCrop.detect(rgba:protected,width:w,height:h,allowColoredBorders:true).didCrop)
    }

    func testLowContrastMatteFallbackRejectsGradualFadeAndSparseEdge() {
        let w=300,h=510
        let fade=image(w,h) {_,y in
            let v=UInt8(min(80,max(0,y-135)/2))
            return (v,v,v,255)
        }
        XCTAssertFalse(SmartCrop.detect(rgba:fade,width:w,height:h,allowColoredBorders:true).didCrop)
        let sparse=image(w,h) {x,y in
            y>=136 && x>290 ? (36,32,28,255) : black
        }
        XCTAssertFalse(SmartCrop.detect(rgba:sparse,width:w,height:h,allowColoredBorders:true).didCrop)
    }
}
