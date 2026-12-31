// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionRGBHistogramTests: XCTestCase {
    func testSameLumaDoesNotHideDifferentColors() throws {
        var a=[UInt8](repeating:0,count:VisionLumaHistogram.byteCount)
        var b=a
        a.replaceSubrange(0..<4,with:[255,0,0,255])
        b.replaceSubrange(0..<4,with:[0,76,0,255])
        let first=VisionSDRSampleScopes.measure(rgba:a),second=VisionSDRSampleScopes.measure(rgba:b)
        XCTAssertEqual(first.luma,second.luma)
        let red=try XCTUnwrap(first.rgb),green=try XCTUnwrap(second.rgb)
        XCTAssertEqual(red.red[255],1);XCTAssertEqual(green.green[76],1)
        XCTAssertNotEqual(red,green)
    }

    func testFullWhiteAndBlackAreMeasuredNotMissing() throws {
        let white=[UInt8](repeating:255,count:VisionLumaHistogram.byteCount)
        let rgb=try XCTUnwrap(VisionSDRSampleScopes.measure(rgba:white).rgb)
        XCTAssertEqual(rgb.opaquePixels,9216)
        XCTAssertEqual(rgb.maximumBin,9216)
        XCTAssertEqual(rgb.red[255],9216);XCTAssertEqual(rgb.green[255],9216);XCTAssertEqual(rgb.blue[255],9216)
        var black=[UInt8](repeating:0,count:VisionLumaHistogram.byteCount)
        for i in stride(from:3,to:black.count,by:4) { black[i]=255 }
        let dark=try XCTUnwrap(VisionSDRSampleScopes.measure(rgba:black).rgb)
        XCTAssertEqual(dark.red[0],9216);XCTAssertEqual(dark.green[0],9216);XCTAssertEqual(dark.blue[0],9216)
    }

    func testPartialAlphaAndMalformedNeverCount() throws {
        var sample=[UInt8](repeating:0,count:VisionLumaHistogram.byteCount)
        sample.replaceSubrange(0..<8,with:[8,32,64,255,255,255,255,254])
        let rgb=try XCTUnwrap(VisionSDRSampleScopes.measure(rgba:sample).rgb)
        XCTAssertEqual(rgb.opaquePixels,1)
        for channel in [rgb.red,rgb.green,rgb.blue] { XCTAssertEqual(channel.reduce(0){$0+Int($1)},1) }
        XCTAssertNil(VisionSDRSampleScopes.measure(rgba:[]).rgb)
        XCTAssertNil(VisionSDRSampleScopes.measure(rgba:[UInt8](repeating:0,count:sample.count)).rgb)
    }
}
