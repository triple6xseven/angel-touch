// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SoundSignalTests: XCTestCase {
    private func signal(_ parts: [[Float]]) throws -> SoundSignal {
        var meter = SoundSignal()
        for pcm in parts { try pcm.withUnsafeBufferPointer { try meter.add($0) } }
        return meter
    }

    func testSilenceAndValuesOverFullScale() throws {
        let silence = try signal([[0, -0.0, 0]])
        XCTAssertEqual(silence.samples, 3)
        XCTAssertNil(silence.peakDB)
        XCTAssertNil(silence.rmsDB)
        let actual = try signal([[1, -2, 0, 0]])
        XCTAssertEqual(try XCTUnwrap(actual.peakDB), 6.0205999, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(actual.rmsDB), 0.9691001, accuracy: 1e-6)
    }

    func testIndependentOfDecoderChunkSizeAndInterleaving() throws {
        let whole = try signal([[0.5, 0, -0.5, 0, 0.5, 0, -0.5, 0]])
        let pieces = try signal([[0.5], [0, -0.5], [0, 0.5, 0], [-0.5, 0]])
        XCTAssertEqual(whole, pieces)
        XCTAssertEqual(try XCTUnwrap(whole.peakDB), -6.0205999, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(whole.rmsDB), -9.03089987, accuracy: 1e-6)
        XCTAssertEqual(whole.samples, 8)
    }

    func testBadBufferNeverCorruptsTheRunningMeasurement() throws {
        let start = try signal([[0.1, 0.5, 0.3]])
        var next = start
        let examples: [[Float]] = [[], [1, .nan], [.infinity], [-.infinity, 0.5]]
        for invalid in examples {
            XCTAssertThrowsError(try invalid.withUnsafeBufferPointer { try next.add($0) })
            XCTAssertEqual(next, start)
        }
    }

    func testIncompleteComparisonIsRejectedEvenWithCorrectContainerDuration() throws {
        let plan = try SoundConversionPlan(sampleRate: 48_000, channels: 2, frames: 2, sourceBytes: 60,
                                           supported: [.wav16])
        let first = try signal([[1, 0]])
        let full = try signal([[1, 0, -1, 0]])
        XCTAssertThrowsError(try SoundSignal.Comparison(input: first, output: full))
        XCTAssertThrowsError(try SoundSignal.Comparison(input: SoundSignal(), output: SoundSignal()))
        let missing = try SoundSignal.Comparison(input: first, output: first)
        XCTAssertThrowsError(try plan.output(format: .wav16, sampleRate: 48_000, channels: 2, frames: 2,
                                             bytes: 52, levels: missing))
        let exact = try SoundSignal.Comparison(input: full, output: full)
        XCTAssertEqual(try plan.output(format: .wav16, sampleRate: 48_000, channels: 2, frames: 2,
                                       bytes: 52, levels: exact).levels, exact)
    }
}
