// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class PCMTerminalRecoveryTests: XCTestCase {
    func testExactBoundedUnitySuffixOnly() {
        let suffix: Range<Int64> = 131856..<132000
        let target: Range<Int64> = 108000..<132000
        let source: Range<Int64> = 72000..<96000
        XCTAssertTrue(PCMTerminalRecovery.eligible(suffix:suffix,expected:[0..<96000, target],source:source,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:suffix,expected:[target,131900..<132000],source:source,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:suffix,expected:[target],source:72000..<84000,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:suffix,expected:[108000..<131900],source:source,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:129951..<132000,expected:[target],source:source,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:131700..<131844,expected:[target],source:source,target:target))
        XCTAssertFalse(PCMTerminalRecovery.eligible(suffix:0..<144,expected:[0..<24000],source:source,target:0..<24000))
    }
    func testDirectSourceWindowPreservesExactOffsetAndRejectsOtherRanges() {
        let source: Range<Int64> = 72000..<96000
        let target: Range<Int64> = 108000..<132000
        XCTAssertEqual(PCMTerminalRecovery.sourceWindow(suffix: 131856..<132000, source: source, target: target), 95856..<96000)
        XCTAssertNil(PCMTerminalRecovery.sourceWindow(suffix: 131856..<131999, source: source, target: target))
        XCTAssertNil(PCMTerminalRecovery.sourceWindow(suffix: 129951..<132000, source: source, target: target))
        XCTAssertNil(PCMTerminalRecovery.sourceWindow(suffix: 131856..<132000, source: 72000..<84000, target: target))
    }

}
