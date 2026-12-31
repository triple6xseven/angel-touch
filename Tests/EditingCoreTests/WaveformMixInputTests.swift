// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class WaveformMixInputTests: XCTestCase {
    private typealias Input = WaveformMixInput

    func testPercentRequiresWholeLinearGainAndAllowsSilence() {
        for percent in 0...100 {
            XCTAssertEqual(Input.gainPercent(" \(percent) ", unit: .percent), percent)
        }
        XCTAssertEqual(Input.gainPercent("007", unit: .percent), 7)
        for text in ["101", "-1", "−1", "-0", "0.0", "99,5", "80%", "1 00", "100."] {
            XCTAssertNil(Input.gainPercent(text, unit: .percent), text)
        }
    }

    func testDecibelsRoundLinearAmplitudeToStoredPercent() {
        let cases = [
            ("-40", 1), ("−40,00", 1), ("−36.48", 1), ("-36,47", 2),
            ("-20", 10), ("-12", 25), ("-10", 32), (" -6.02 ", 50),
            ("−3", 71), ("−2,5", 75), ("-0.05", 99), ("-0.04", 100),
            ("-0,00", 100), ("0", 100)
        ]
        for (text, percent) in cases {
            XCTAssertEqual(Input.gainPercent(text, unit: .decibels), percent, text)
        }
        for text in ["-40.01", "-41", "-40.000", "0,01", "6", "− 6", "-6 dB", "−∞", "-0.001"] {
            XCTAssertNil(Input.gainPercent(text, unit: .decibels), text)
        }
    }

    func testEveryNonzeroStoredGainSurvivesTwoDecimalDBDisplay() {
        for percent in 1...100 {
            let hundredths = Int((-2_000 * log10(Double(percent) / 100)).rounded())
            let fraction = String(100 + hundredths % 100).dropFirst()
            let text = "−\(hundredths / 100),\(fraction)"
            XCTAssertEqual(Input.gainPercent(text, unit: .decibels), percent, text)
        }
    }

    func testSecondsUseNearestTickWithHalfTicksUp() {
        let cases: [(String, Int64)] = [
            ("0", 0), ("0,000833", 0), ("0.000834", 1),
            ("0.002499", 1), ("0.002500", 2), ("0,0075", 5),
            (" 1,25 ", 750), ("1.999999", 1_200), ("2.000000", 1_200)
        ]
        for (text, ticks) in cases {
            XCTAssertEqual(Input.sourceTicks(text, unit: .seconds, maximum: 1_200), ticks, text)
        }
    }

    func testSecondsNeverRoundAnOutOfRangeInputBackOntoTheClip() {
        XCTAssertEqual(Input.sourceTicks("0", unit: .seconds, maximum: 0), 0)
        XCTAssertNil(Input.sourceTicks("0.000001", unit: .seconds, maximum: 0))
        XCTAssertEqual(Input.sourceTicks("0,001666", unit: .seconds, maximum: 1), 1)
        XCTAssertNil(Input.sourceTicks("0,001667", unit: .seconds, maximum: 1))
        XCTAssertEqual(Input.sourceTicks("1.005", unit: .seconds, maximum: 603), 603)
        XCTAssertNil(Input.sourceTicks("1.005001", unit: .seconds, maximum: 603))
        XCTAssertNil(Input.sourceTicks("1.000001", unit: .seconds, maximum: 600))
        XCTAssertNil(Input.sourceTicks("1.0000000", unit: .seconds, maximum: 600))
        XCTAssertNil(Input.sourceTicks("-0.000001", unit: .seconds, maximum: 600))
        XCTAssertNil(Input.sourceTicks("1", unit: .seconds, maximum: -1))
    }

    func testTicksAndSecondsRemainExactAboveDoublePrecision() {
        let exact: Int64 = 9_007_199_254_740_993
        XCTAssertEqual(Input.sourceTicks(String(exact), unit: .ticks, maximum: exact), exact)
        XCTAssertNil(Input.sourceTicks(String(exact), unit: .ticks, maximum: exact - 1))
        XCTAssertEqual(Input.sourceTicks("15011998757901,655", unit: .seconds, maximum: exact), exact)
        XCTAssertNil(Input.sourceTicks("15011998757901.655001", unit: .seconds, maximum: exact))
        XCTAssertEqual(Input.sourceTicks(" 9223372036854775807 ", unit: .ticks, maximum: .max), Int64.max)
        XCTAssertNil(Input.sourceTicks("9223372036854775808", unit: .ticks, maximum: .max))
        XCTAssertEqual(Input.sourceTicks("15372286728091293.011666", unit: .seconds, maximum: .max), Int64.max)
        XCTAssertNil(Input.sourceTicks("15372286728091293.011667", unit: .seconds, maximum: .max))
        XCTAssertNil(Input.sourceTicks("15372286728091294", unit: .seconds, maximum: .max))
        XCTAssertNil(Input.sourceTicks(String(Int64.max), unit: .seconds, maximum: .max))
    }

    func testRejectsWrongUnitsAndInvalidTickCounts() {
        XCTAssertNil(Input.gainPercent("1", unit: .ticks))
        XCTAssertNil(Input.gainPercent("1", unit: .seconds))
        XCTAssertNil(Input.sourceTicks("1", unit: .percent, maximum: 600))
        XCTAssertNil(Input.sourceTicks("0", unit: .decibels, maximum: 600))
        XCTAssertEqual(Input.sourceTicks(" 0 ", unit: .ticks, maximum: 0), 0)
        XCTAssertNil(Input.sourceTicks("0", unit: .ticks, maximum: -1))
        for text in ["601", "-1", "−0", "1.0", "1,0", "1 tick"] {
            XCTAssertNil(Input.sourceTicks(text, unit: .ticks, maximum: 600), text)
        }
    }

    func testRejectsAmbiguousMalformedAndOversizedInputBeforeConversion() {
        let invalid = [
            "", "  ", ".", ",", "-", "−", "−-1", "--1", "+0", "0.", "1,",
            "1,2.3", "0..1", "0,,1", "1 000", "1\u{00a0}000", "1,000,000",
            "0e1", "1E+1", "NaN", "inf", "Infinity", "0x10", "0\n1",
            "1\u{0000}", "１２", String(repeating: "0", count: 65),
            String(repeating: " ", count: 4_096) + "0"
        ]
        for text in invalid {
            XCTAssertNil(Input.gainPercent(text, unit: .percent))
            XCTAssertNil(Input.gainPercent(text, unit: .decibels))
            XCTAssertNil(Input.sourceTicks(text, unit: .seconds, maximum: .max))
            XCTAssertNil(Input.sourceTicks(text, unit: .ticks, maximum: .max))
        }
    }
}
