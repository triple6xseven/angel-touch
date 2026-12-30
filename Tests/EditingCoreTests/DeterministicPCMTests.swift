// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DeterministicPCMTests: XCTestCase {
    private func render(_ renderer: DeterministicPCMRenderer, range: Range<Int64>, chunk: Int,
                        read: (Range<Int64>) throws -> [Float]) throws -> [Float] {
        var result: [Float] = []
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            let end = min(cursor + Int64(chunk), range.upperBound)
            result += try renderer.render(cursor..<end, read: read)
            cursor = end
        }
        return result
    }
    private func source(_ range: Range<Int64>, hz: Double = 440, rate: Double = 16_000) -> [Float] {
        range.map { Float(sin(2 * .pi * hz * Double($0) / rate) * 0.4) }
    }
    private func rms(_ values: [Float]) -> Double {
        sqrt(values.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(values.count))
    }
    func testExactClockAndFractionForActualTwoSecondSource() throws {
        let span = try XCTUnwrap(DeterministicPCMSpan(source: 0..<32_000, sourceSupport: 0..<32_000,
            timeline: 48_000..<240_000, sampleRate: 16_000, channels: 1))
        XCTAssertEqual(span.position(at: 48_000)?.whole, 0)
        XCTAssertEqual(span.position(at: 239_999)?.whole, 31_999)
        XCTAssertEqual(try XCTUnwrap(span.position(at: 239_999)).fraction, 5.0 / 6, accuracy: 1e-14)
        XCTAssertNil(span.position(at: 240_000))
        XCTAssertEqual(DeterministicPCMSpan.frames(ticks: 600..<1200, sampleRate: 16_000), 16_000..<32_000)
        XCTAssertNil(DeterministicPCMSpan.frames(ticks: 1..<600, sampleRate: 16_000))
    }
    func testChunkIndependenceAndNonzeroAsymmetricTerminalWindow() throws {
        let span = try XCTUnwrap(DeterministicPCMSpan(source: 0..<32_000, sourceSupport: 0..<32_000,
            timeline: 48_000..<240_000, sampleRate: 16_000, channels: 1, gain: 0.5))
        let renderer = DeterministicPCMRenderer(span: span)
        let read: (Range<Int64>) -> [Float] = { range in
            range.map { Float(sin(Double($0) * 0.051 + Double($0 * $0) * 0.000002) * 0.4) }
        }
        let tail: Range<Int64> = 239_348..<240_000
        let direct = try renderer.render(tail, read: read)
        let partitioned = try render(renderer, range: tail, chunk: 17, read: read)
        XCTAssertEqual(direct, partitioned)
        XCTAssertEqual(direct.count, 652 * 2)
        XCTAssertGreaterThan(rms(direct), 0.04)
        XCTAssertNotEqual(direct[1], 0)
        XCTAssertEqual(direct[0], direct[1])
    }
    func testFrequenciesAndRMSAtHalfAndDoubleSpeed() throws {
        for (frames, expected) in [(192_000, 220.0), (48_000, 880.0)] {
            let span = try XCTUnwrap(DeterministicPCMSpan(source: 0..<32_000, sourceSupport: 0..<32_000,
                timeline: 0..<Int64(frames), sampleRate: 16_000, channels: 1))
            let renderer = DeterministicPCMRenderer(span: span)
            let pcm = try render(renderer, range: 4_800..<28_800, chunk: 1024, read: { self.source($0) })
            let mono = stride(from: 0, to: pcm.count, by: 2).map { Double(pcm[$0]) }
            func power(_ hz: Double) -> Double {
                let re = mono.enumerated().reduce(0.0) { $0 + $1.element * cos(2 * .pi * hz * Double($1.offset) / 48_000) }
                let im = mono.enumerated().reduce(0.0) { $0 + $1.element * sin(2 * .pi * hz * Double($1.offset) / 48_000) }
                return re*re + im*im
            }
            XCTAssertGreaterThan(power(expected), 500 * max(power(440), 1e-9))
            XCTAssertEqual(rms(pcm), 0.4 / sqrt(2), accuracy: 0.004)
        }
    }
    func testUnityStereoNeverFiltersOrLeaksOutsideAuthoredSupport() throws {
        let span = try XCTUnwrap(DeterministicPCMSpan(source: 10..<14, sourceSupport: 10..<14,
            timeline: 20..<24, sampleRate: 48_000, channels: 2, gain: 0.5))
        let result = try DeterministicPCMRenderer(span: span).render(20..<24) { range in
            XCTAssertEqual(range, 10..<14)
            return [0.2,0.4,0.6,0.8,-0.2,-0.4,-0.6,-0.8]
        }
        XCTAssertEqual(result, [0.1,0.2,0.3,0.4,-0.1,-0.2,-0.3,-0.4])
    }
    func testActualGapAndTerminalSampleWindowsAreNotFilled() throws {
        let a = try XCTUnwrap(DeterministicPCMSpan(source: 0..<32_000, sourceSupport: 0..<32_000,
            timeline: 19_200..<67_200, sampleRate: 16_000, channels: 1))
        let b = try XCTUnwrap(DeterministicPCMSpan(source: 0..<16_000, sourceSupport: 0..<16_000,
            timeline: 96_000..<192_000, sampleRate: 16_000, channels: 1))
        let lanes = [DeterministicPCMRenderer(span: a), DeterministicPCMRenderer(span: b)]
        let gap = try DeterministicPCMMix.render(67_200..<71_296, lanes: lanes) { _,_ in XCTFail("Gap read"); return [] }
        XCTAssertTrue(gap.allSatisfy { $0 == 0 })
        let tail = try DeterministicPCMMix.render(191_349..<192_000, lanes: lanes) { lane, range in
            XCTAssertEqual(lane, 1); XCTAssertLessThanOrEqual(range.upperBound, 16_000)
            return self.source(range)
        }
        XCTAssertEqual(tail.count, 651 * 2)
        XCTAssertGreaterThan(rms(tail), 0.05)
        XCTAssertThrowsError(try DeterministicPCMMix.render(191_349..<192_000, lanes: lanes) { _,_ in [] }) {
            XCTAssertEqual($0 as? DeterministicPCMRenderer.Failure, .incompleteSource)
        }
        let after = try DeterministicPCMMix.render(192_000..<196_096, lanes: lanes) { _,_ in XCTFail("Trailing read"); return [] }
        XCTAssertTrue(after.allSatisfy { $0 == 0 })
    }
    func testDownsampleSuppressesAboveNyquistAndRejectsBadInput() throws {
        let span = try XCTUnwrap(DeterministicPCMSpan(source: 0..<48_000, sourceSupport: 0..<48_000,
            timeline: 0..<12_000, sampleRate: 48_000, channels: 1))
        let renderer = DeterministicPCMRenderer(span: span)
        let wanted = try renderer.render(1024..<2048) { self.source($0, hz: 1_000, rate: 48_000) }
        let aliased = try renderer.render(1024..<2048) { self.source($0, hz: 17_000, rate: 48_000) }
        XCTAssertGreaterThan(rms(wanted), 0.27)
        XCTAssertLessThan(rms(aliased), 0.005)
        XCTAssertThrowsError(try renderer.render(1024..<2048) { Array(repeating: .nan, count: $0.count) })
        XCTAssertThrowsError(try renderer.render(0..<4097) { _ in [] })
    }
    func testSplitAtAlignedBoundaryKeepsCommonPhase() throws {
        let support: Range<Int64> = 0..<32_000
        let full = try XCTUnwrap(DeterministicPCMSpan(source: support, sourceSupport: support,
            timeline: 0..<192_000, sampleRate: 16_000, channels: 1))
        let left = try XCTUnwrap(DeterministicPCMSpan(source: 0..<16_000, sourceSupport: support,
            timeline: 0..<96_000, sampleRate: 16_000, channels: 1))
        let right = try XCTUnwrap(DeterministicPCMSpan(source: 16_000..<32_000, sourceSupport: support,
            timeline: 96_000..<192_000, sampleRate: 16_000, channels: 1))
        let read: (Range<Int64>) -> [Float] = { self.source($0) }
        let expected = try DeterministicPCMRenderer(span: full).render(95_700..<96_300, read: read)
        let a = try DeterministicPCMRenderer(span: left).render(95_700..<96_000, read: read)
        let b = try DeterministicPCMRenderer(span: right).render(96_000..<96_300, read: read)
        XCTAssertEqual(expected, a+b)
    }

    func testMixedOverlapsSaturateOnlyAfterSummingAndReadBound() throws {
        let spanA = try XCTUnwrap(DeterministicPCMSpan(source: 0..<10, sourceSupport: 0..<10,
            timeline: 10..<20, sampleRate: 48_000, channels: 1))
        let spanB = try XCTUnwrap(DeterministicPCMSpan(source: 0..<10, sourceSupport: 0..<10,
            timeline: 15..<25, sampleRate: 48_000, channels: 1))
        let result = try DeterministicPCMMix.render(5..<30, lanes: [
            DeterministicPCMRenderer(span: spanA), DeterministicPCMRenderer(span: spanB)
        ]) { lane, r in Array(repeating: lane == 0 ? 0.8 : 0.7, count: r.count) }
        XCTAssertEqual(result[0..<10], ArraySlice(Array(repeating: Float(0), count: 10)))
        XCTAssertEqual(result[10..<20], ArraySlice(Array(repeating: Float(0.8), count: 10)))
        XCTAssertEqual(result[20..<30], ArraySlice(Array(repeating: Float(1), count: 10)))
        XCTAssertEqual(result[30..<40], ArraySlice(Array(repeating: Float(0.7), count: 10)))
        XCTAssertEqual(result[40..<50], ArraySlice(Array(repeating: Float(0), count: 10)))
        let long = try XCTUnwrap(DeterministicPCMSpan(source: 0..<691_200_000, sourceSupport: 0..<691_200_000,
            timeline: 0..<172_800_000, sampleRate: 192_000, channels: 2))
        let block = try DeterministicPCMRenderer(span: long).render(172_795_904..<172_800_000) { r in
            XCTAssertLessThanOrEqual(r.count, 16_448)
            return Array(repeating: 0.1, count: r.count * 2)
        }
        XCTAssertEqual(block.count, 8192)
        XCTAssertThrowsError(try DeterministicPCMRenderer(span: long).render(Int64.min..<Int64.max) { _ in [] })
    }

}
