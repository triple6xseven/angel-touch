// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class BeatAnalyzerTests: XCTestCase {
    // These are synthetic diagnostic RMS envelopes, not synthesized audio or
    // music. Each pulse occupies three real 20ms observation bins.
    private func time(_ bin: Int, duration: Double) -> Double {
        let left = Double(bin) * 0.02
        return (left + min(duration, Double(bin + 1) * 0.02)) * 0.5
    }

    private func diagnostic(duration: Double, pulses: [(Int, Double)] = [],
                            missing: Set<Int> = [], baseline: (Int) -> Double = { _ in 0.02 }) -> [HighlightSample] {
        let count = min(15_000, Int(ceil(duration / 0.02)))
        var values = (0..<count).map(baseline)
        for (start, level) in pulses where start >= 0 && start < count {
            for i in start..<min(count, start + 3) { values[i] = level }
        }
        return (0..<count).filter { !missing.contains($0) }.map {
            .init(time: time($0, duration: duration), audioRMS: values[$0])
        }
    }

    func testNativeCadenceReturnsObservedAttackTimesAndNoMissingGridMarker() {
        let duration = 6.5
        let starts = (0..<12).filter { $0 != 3 }.map { 12 + $0 * 25 }
        let samples = diagnostic(duration: duration, pulses: starts.map { ($0, 0.5) })
        let found = BeatAnalyzer.analyze(samples: samples, duration: duration)
        XCTAssertEqual(found.markers.map(\.time), starts.map { time($0, duration: duration) })
        XCTAssertEqual(found.estimatedBPM ?? 0, 120, accuracy: 0.5)
        XCTAssertTrue(found.markers.allSatisfy { (0...1).contains($0.strength) && $0.strength > 0 })
        XCTAssertFalse(found.markers.contains { $0.time == time(87, duration: duration) })
        XCTAssertEqual(BeatAnalyzer.analyze(samples: Array(samples.reversed()), duration: duration), found)
    }

    func testSilenceContinuousToneAndSingleSustainedAttackAreNotRhythm() {
        let duration = 6.0
        let controls = [diagnostic(duration: duration, baseline: { _ in 0 }),
                        diagnostic(duration: duration, baseline: { _ in 0.9 }),
                        diagnostic(duration: duration, baseline: { $0 < 50 ? 0.02 : 0.8 }),
                        diagnostic(duration: duration, pulses: [(25, 0.8), (100, 0.9), (200, 1)]),
                        (0..<300).map { HighlightSample(time: time($0, duration: duration), sceneActivity: 1) }]
        for values in controls {
            XCTAssertEqual(BeatAnalyzer.analyze(samples: values, duration: duration), .init(markers: [], estimatedBPM: nil))
        }
    }

    func testIrregularExplosionsAndTinyRmsNoiseAreNotPromoted() {
        let starts = [25, 46, 99, 117, 185, 203, 252, 297, 315, 401, 434, 507, 572]
        let irregular = diagnostic(duration: 12, pulses: starts.map { ($0, 0.6) })
        XCTAssertTrue(BeatAnalyzer.analyze(samples: irregular, duration: 12).markers.isEmpty)
        let tiny = diagnostic(duration: 6, pulses: stride(from: 25, through: 250, by: 25).map { ($0, 0.016) }, baseline: { _ in 0.004 })
        XCTAssertTrue(BeatAnalyzer.analyze(samples: tiny, duration: 6).markers.isEmpty)
    }

    func testOneMissedPulseAndExtraOutlierDoNotCreateSyntheticBeats() {
        let duration = 7.0
        let starts = stride(from: 25, through: 300, by: 25).filter { $0 != 125 }
        let samples = diagnostic(duration: duration, pulses: starts.map { ($0, 0.4) } + [(162, 0.8)])
        let found = BeatAnalyzer.analyze(samples: samples, duration: duration)
        XCTAssertEqual(found.markers.map(\.time), starts.map { time($0, duration: duration) })
        XCTAssertEqual(found.estimatedBPM ?? 0, 120, accuracy: 0.5)
        XCTAssertFalse(found.markers.contains { $0.time == time(125, duration: duration) || $0.time == time(162, duration: duration) })
    }

    func testQuantizedJitterAndChangingLoudnessPreserveActualMarkers() {
        let duration = 6.0
        let starts = (0..<10).map { 25 + $0 * 25 + ($0.isMultiple(of: 2) ? -1 : 1) }
        let pulses = starts.enumerated().map { index, bin in (bin, 0.12 + Double(index % 6) * 0.05) }
        let samples = diagnostic(duration: duration, pulses: pulses, baseline: { 0.013 + 0.0001 * Double($0) })
        let found = BeatAnalyzer.analyze(samples: samples, duration: duration)
        XCTAssertEqual(found.markers.map(\.time), starts.map { time($0, duration: duration) })
        XCTAssertEqual(found.estimatedBPM ?? 0, 120, accuracy: 3)
    }

    func testUnknownAndLongQuietGapsCannotJoinTooShortSequences() {
        let starts = [25, 50, 75, 100, 150, 175, 200, 225]
        let unknown = diagnostic(duration: 6, pulses: starts.map { ($0, 0.5) }, missing: Set(115..<136))
        XCTAssertTrue(BeatAnalyzer.analyze(samples: unknown, duration: 6).markers.isEmpty)
        let quiet = [25, 50, 75, 100, 300, 325, 350, 375]
        XCTAssertTrue(BeatAnalyzer.analyze(samples: diagnostic(duration: 9, pulses: quiet.map { ($0, 0.5) }), duration: 9).markers.isEmpty)
    }

    func testDifferentSupportedCadencesRetainMarkersButDoNotClaimOneTempo() {
        let duration = 16.0
        let starts = Array(stride(from: 25, to: 200, by: 25)) + Array(stride(from: 400, through: 640, by: 40))
        let samples = diagnostic(duration: duration, pulses: starts.map { ($0, 0.5) })
        let found = BeatAnalyzer.analyze(samples: samples, duration: duration)
        XCTAssertEqual(found.markers.map(\.time), starts.map { time($0, duration: duration) })
        XCTAssertNil(found.estimatedBPM)
    }

    func testInvalidRowsAndAnalysisCapsAreSafe() {
        let invalid = [HighlightSample(time: .nan, audioRMS: 1), .init(time: -1, audioRMS: 1),
                       .init(time: 1, audioRMS: .infinity), .init(time: 1.02, audioRMS: -1),
                       .init(time: 1.04, audioRMS: 1.01), .init(time: 6, audioRMS: 1)]
        XCTAssertTrue(BeatAnalyzer.analyze(samples: invalid, duration: 6).markers.isEmpty)
        for duration in [Double.nan, .infinity, -1, 0, 300.01] {
            XCTAssertNil(BeatAnalyzer.analyze(samples: invalid, duration: duration).estimatedBPM)
        }
        let tooMany = [HighlightSample](repeating: .init(time: 0.01, audioRMS: 1), count: 15_001)
        XCTAssertTrue(BeatAnalyzer.analyze(samples: tooMany, duration: 300).markers.isEmpty)
    }

    func testFiveMinuteBoundAndFastCadence() {
        let duration = 300.0
        let starts = Array(stride(from: 25, to: 15_000, by: 25))
        let samples = diagnostic(duration: duration, pulses: starts.map { ($0, 0.4) })
        XCTAssertEqual(samples.count, 15_000)
        let found = BeatAnalyzer.analyze(samples: samples, duration: duration)
        XCTAssertEqual(found.markers.count, 599)
        XCTAssertEqual(found.markers.map(\.time), starts.map { time($0, duration: duration) })
        XCTAssertEqual(found.estimatedBPM ?? 0, 120, accuracy: 0.5)
        let fast = (0..<20).map { Int((25 + Double($0) * 12.5).rounded()) }
        let quick = BeatAnalyzer.analyze(samples: diagnostic(duration: 6, pulses: fast.map { ($0, 0.5) }), duration: 6)
        XCTAssertEqual(quick.markers.count, fast.count)
        XCTAssertEqual(quick.estimatedBPM ?? 0, 240, accuracy: 4)
    }
}
