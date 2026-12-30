// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionLumaHistogramTests: XCTestCase {
    private typealias Scope = VisionLumaHistogram

    private func put(_ pixel: [UInt8], x: Int, y: Int, into sample: inout [UInt8]) {
        let start = (y * Scope.columns + x) * 4
        sample.replaceSubrange(start..<start + 4, with: pixel)
    }

    func testUnavailableDoesNotBecomeAZeroMeasurement() {
        XCTAssertEqual(Scope.measure(rgba: []), .unavailable)
        XCTAssertEqual(Scope.measure(rgba: [UInt8](repeating: 255, count: Scope.byteCount - 1)), .unavailable)
        XCTAssertEqual(Scope.measure(rgba: [UInt8](repeating: 255, count: Scope.byteCount + 4)), .unavailable)
    }

    func testTransparentAndPartiallyOpaquePixelsAreNotMeasured() {
        var sample = [UInt8](repeating: 0, count: Scope.byteCount)
        put([255, 0, 0, 0], x: 0, y: 0, into: &sample)
        put([127, 127, 127, 254], x: Scope.columns - 1, y: Scope.rows - 1, into: &sample)
        XCTAssertEqual(Scope.measure(rgba: sample), .noOpaquePixels)
    }

    func testExactBlackWhiteAndPrimaryLumaBinsInSeparateColumns() throws {
        var sample = [UInt8](repeating: 0, count: Scope.byteCount)
        put([0, 0, 0, 255], x: 0, y: 0, into: &sample)
        put([255, 255, 255, 255], x: Scope.columns - 1, y: Scope.rows - 1, into: &sample)
        put([255, 0, 0, 255], x: 1, y: 1, into: &sample)
        put([0, 255, 0, 255], x: 2, y: 2, into: &sample)
        put([0, 0, 255, 255], x: 3, y: 3, into: &sample)
        put([255, 255, 255, 254], x: 0, y: 2, into: &sample)
        guard case let .measured(bins, opaque) = Scope.measure(rgba: sample) else {
            return XCTFail("Expected measured opaque sample")
        }
        XCTAssertEqual(opaque, 5)
        XCTAssertEqual(bins.count, Scope.columns * Scope.levels)
        XCTAssertEqual(bins[0], 1)
        XCTAssertEqual(bins[(Scope.columns - 1) * Scope.levels + Scope.levels - 1], 1)
        XCTAssertEqual(bins[1 * Scope.levels + 13], 1)
        XCTAssertEqual(bins[2 * Scope.levels + 45], 1)
        XCTAssertEqual(bins[3 * Scope.levels + 4], 1)
        XCTAssertEqual(bins.reduce(0) { $0 + Int($1) }, 5)
    }

    func testFullOpaqueSampleConservesEveryPixelWithoutCounterOverflow() {
        let allWhite = [UInt8](repeating: 255, count: Scope.byteCount)
        guard case let .measured(bins, opaque) = Scope.measure(rgba: allWhite) else {
            return XCTFail("Expected measured opaque white")
        }
        XCTAssertEqual(opaque, Scope.columns * Scope.rows)
        for x in 0..<Scope.columns {
            XCTAssertEqual(bins[x * Scope.levels + Scope.levels - 1], UInt16(Scope.rows))
        }
        XCTAssertEqual(bins.reduce(0) { $0 + Int($1) }, opaque)
    }
}
