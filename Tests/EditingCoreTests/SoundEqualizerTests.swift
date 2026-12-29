// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class SoundEqualizerTests: XCTestCase {
    private let flat = [0, 0, 0, 0, 0]
    private let ceiling = Float(pow(10.0, -1.0 / 20))

    private func render(_ input: [Float], rate: Int = 48_000, channels: Int = 1,
                        gain: Int = 100, levels: [Int]? = nil, block: Int = 16_384) throws
        -> (samples: [Float], peak: Double, reduction: Double) {
        let settings = try SoundEqualizer(gainPercent: gain, levels: levels ?? flat)
        var filter = try SoundEqualizerFilter(settings: settings, sampleRate: rate, channels: channels)
        var samples: [Float] = []
        func collect(_ part: UnsafeBufferPointer<Float>) {
            XCTAssertFalse(part.isEmpty)
            XCTAssertLessThanOrEqual(part.count, channels * 16_384)
            XCTAssertEqual(part.count % channels, 0)
            samples.append(contentsOf: part)
        }
        try input.withUnsafeBufferPointer { pcm in
            var start = 0
            while start < pcm.count {
                let end = min(start + block * channels, pcm.count)
                try filter.process(UnsafeBufferPointer(rebasing: pcm[start..<end]), emit: collect)
                start = end
            }
        }
        try filter.finish(emit: collect)
        XCTAssertEqual(samples.count, input.count)
        XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= ceiling })
        return (samples, filter.preLimiterPeak, filter.maximumReductionDB)
    }

    func testInvalidGainsAndOutOfBandRequestsAreRejected() throws {
        for gain in [-1, 301, .max] {
            XCTAssertThrowsError(try SoundEqualizer(gainPercent: gain, levels: flat))
        }
        for levels in [[], [0, 1, 2, 3], flat + [1], [0, 0, 13, 0, 0], [0, -13, 0, 0, 0]] {
            XCTAssertThrowsError(try SoundEqualizer(gainPercent: 100, levels: levels))
        }
        XCTAssertEqual(SoundEqualizer.bands, [80, 250, 1_000, 3_000, 10_000])
        XCTAssertEqual(SoundEqualizer.availableBands(at: 8_000), [80, 250, 1_000, 3_000])
        XCTAssertEqual(SoundEqualizer.availableBands(at: 22_050), SoundEqualizer.bands)
        let high = try SoundEqualizer(gainPercent: 100, levels: [0, 0, 0, 0, -1])
        XCTAssertFalse(high.isFlat)
        XCTAssertFalse(high.supported(at: 16_000))
        XCTAssertThrowsError(try SoundEqualizerFilter(settings: high, sampleRate: 16_000, channels: 1))
        let settings = try SoundEqualizer(gainPercent: 100, levels: flat)
        XCTAssertTrue(settings.isFlat)
        XCTAssertTrue(settings.supported(at: 8_000))
        XCTAssertFalse(try SoundEqualizer(gainPercent: 99, levels: flat).isFlat)
        for rate in [0, 7_999, 192_001, Int.max] {
            XCTAssertEqual(SoundEqualizer.availableBands(at: rate), [])
            XCTAssertFalse(settings.supported(at: rate))
            XCTAssertThrowsError(try SoundEqualizerFilter(settings: settings, sampleRate: rate, channels: 1))
        }
        for channels in [0, 3, 6] {
            XCTAssertThrowsError(try SoundEqualizerFilter(settings: settings, sampleRate: 48_000, channels: channels))
        }
    }

    func testUnityAndMutePreserveFrameCountForAllBufferEdges() throws {
        for rate in [8_000, 44_100, 48_000, 192_000] {
            let delay = Int((Double(rate) * 0.005).rounded())
            for count in [0, 1, delay - 1, delay, delay + 1, delay * 3 + 7] {
                let pcm: [Float] = (0..<count).map { Float(($0 % 17) - 8) / 16 }
                let unity = try render(pcm, rate: rate, block: 37)
                XCTAssertEqual(unity.samples, pcm)
                XCTAssertEqual(unity.reduction, 0)
                let mute = try render(pcm, rate: rate, gain: 0, block: 11)
                XCTAssertEqual(mute.samples, [Float](repeating: 0, count: count))
                XCTAssertEqual(mute.peak, 0)
            }
        }
        let silence = [Float](repeating: 0, count: 32_768)
        let delivered = try render(silence, channels: 2, gain: 300, levels: [12, 12, 12, 12, 12])
        XCTAssertEqual(delivered.samples, silence)
        XCTAssertEqual(delivered.reduction, 0)
    }

    func testQuietGainIsLinearAndMaximumIsThreeTimes() throws {
        let pcm: [Float] = [0.125, -0.25, 0, 0.25, -0.125]
        let result = try render(pcm, gain: 300)
        XCTAssertEqual(result.samples, pcm.map { $0 * 3 })
        XCTAssertEqual(result.peak, 0.75)
        XCTAssertEqual(result.reduction, 0)
        XCTAssertEqual(try render(pcm, gain: 25).samples, pcm.map { $0 / 4 })
    }

    func testEachBandReachesItsCenterGainAndCutInSteadyState() throws {
        // One quarter second at 48 kHz is a whole number of periods for every band.
        let rate = 48_000
        for (index, hz) in SoundEqualizer.bands.enumerated() {
            let step = Double(hz) * 2 * Double.pi / Double(rate)
            let pcm = (0..<(rate / 2)).map { Float(sin(Double($0) * step) * 0.025) }
            let baseline = pcm.suffix(rate / 4).reduce(0.0) { $0 + Double($1) * Double($1) }
            for db in [-12, 6] {
                var levels = flat
                levels[index] = db
                let result = try render(pcm, levels: levels, block: 977)
                let energy = result.samples.suffix(rate / 4).reduce(0.0) { $0 + Double($1) * Double($1) }
                XCTAssertEqual(10 * log10(energy / baseline), Double(db), accuracy: 0.01, "\(hz) Hz")
                XCTAssertEqual(result.reduction, 0)
            }
        }
    }

    func testLimiterCatchesBoundaryImpulsesAndLinksStereo() throws {
        for rate in [8_000, 44_100, 192_000] {
            let frames = 2_501
            var pcm = [Float](repeating: 0, count: frames * 2)
            let spikes = [0, 1, 996, 997, 998, frames - 1]
            for i in spikes {
                pcm[2 * i] = 1
                pcm[2 * i + 1] = -0.25
            }
            let result = try render(pcm, rate: rate, channels: 2, gain: 300, block: 997)
            XCTAssertEqual(result.peak, 3, accuracy: 1e-10)
            XCTAssertEqual(result.reduction, 20 * log10(3.0) + 1, accuracy: 1e-6)
            for i in spikes {
                XCTAssertEqual(result.samples[2 * i], ceiling, accuracy: 1e-6)
                XCTAssertEqual(result.samples[2 * i + 1], -ceiling / 4, accuracy: 1e-6)
            }
            XCTAssertEqual(result.samples.filter { $0 != 0 }.count, spikes.count * 2)
        }
    }

    func testGentleAttackAndReleaseAlsoProtectOppositeChannel() throws {
        let rate = 8_000
        let hit = 160
        var pcm = [Float](repeating: 0.125, count: rate * 2)
        pcm[2 * hit + 1] = -2
        let result = try render(pcm, rate: rate, channels: 2, block: 23)
        let quietSide = stride(from: 0, to: result.samples.count, by: 2).map { result.samples[$0] }
        XCTAssertEqual(result.samples[2 * hit + 1], -ceiling, accuracy: 0.00001)
        XCTAssertEqual(quietSide[hit - 41], 0.125)
        XCTAssertLessThan(quietSide[hit - 20], 0.125)
        XCTAssertGreaterThan(quietSide[hit - 20], quietSide[hit])
        XCTAssertEqual(quietSide[hit], 0.125 * ceiling / 2, accuracy: 0.00001)
        XCTAssertLessThan(quietSide[hit + 1], 0.065)
        XCTAssertGreaterThan(quietSide[hit + 640], quietSide[hit + 1])
        XCTAssertEqual(quietSide[rate - 1], 0.125, accuracy: 1e-5)
        for t in (hit - 40)...hit { XCTAssertLessThanOrEqual(quietSide[t], quietSide[t - 1]) }
        for t in (hit + 1)...(hit + 700) { XCTAssertGreaterThanOrEqual(quietSide[t], quietSide[t - 1]) }
    }

    func testRollingLimiterMatchesExplicitPeakWindowsForOverlappingHits() throws {
        let delay = 40  // 5 ms at 8 kHz
        let width = delay + 1
        let signal: [Float] = (0..<1_103).map { frame in
            if frame % 127 == 3 { return -1.9 }
            if frame % 127 == 8 { return 1.65 }
            if frame % 257 > 150 { return Float(frame % 41 + 1) / 17 }
            return 0.1
        }
        let ceiling = pow(10.0, -1.0 / 20)
        let required = signal.map { log(max(1, abs(Double($0)) / ceiling)) }
        // Direct O(N × D) reference with no ring or monotone queue.
        var maxima: [Double] = []
        for end in 0..<(signal.count + delay) {
            let lo = max(0, end - delay)
            let hi = min(signal.count - 1, end)
            maxima.append(try XCTUnwrap(required[lo...hi].max()))
        }
        var previous = 0.0
        let release = exp(-1.0 / 640)
        let result = try render(signal, rate: 8_000, block: 13)
        for t in signal.indices {
            let mean = maxima[t..<(t + width)].reduce(0, +) / Double(width)
            previous = max(required[t], mean, previous * release)
            let expected = Double(signal[t]) * exp(-previous)
            XCTAssertEqual(Double(result.samples[t]), expected, accuracy: 1e-6, "sample \(t)")
        }
    }

    func testSignalIsIdenticalAcrossBufferBoundariesWithoutStereoBleed() throws {
        var pcm = [Float](repeating: 0, count: 42_004)
        for i in 0..<(pcm.count / 2) {
            pcm[i * 2] = i % 1009 == 0 ? 1.5 : Float(i % 79 - 39) / 320
        }
        let levels = [4, -12, 12, 1, -8]
        let first = try render(pcm, channels: 2, gain: 180, levels: levels)
        XCTAssertGreaterThan(first.reduction, 0)
        XCTAssertTrue(stride(from: 1, to: first.samples.count, by: 2).allSatisfy { first.samples[$0] == 0 })
        for block in [1, 151, 240, 2_048] {
            let next = try render(pcm, channels: 2, gain: 180, levels: levels, block: block)
            XCTAssertTrue(first.samples.elementsEqual(next.samples), "block \(block)")
            XCTAssertEqual(first.peak, next.peak)
            XCTAssertEqual(first.reduction, next.reduction)
        }
    }

    func testFiniteExtremeInputDoesNotOverflowTheFilter() throws {
        let maxValue = Float.greatestFiniteMagnitude
        let frames: [Float] = [maxValue, -maxValue, 0, Float.leastNonzeroMagnitude, 0.5]
        let result = try render(frames, rate: 192_000, gain: 300, levels: [12, 12, 12, 12, 12])
        XCTAssertTrue(result.peak.isFinite)
        XCTAssertGreaterThan(result.peak, Double(maxValue))
        XCTAssertTrue(result.reduction.isFinite)
        XCTAssertGreaterThan(result.reduction, 700)
        XCTAssertGreaterThan(result.samples.map { abs($0) }.max() ?? 0, 0.89)
    }

    func testRejectedChunksNeverEmitAndFinishedStreamCannotBeReused() throws {
        let settings = try SoundEqualizer(gainPercent: 100, levels: flat)
        let rejected: [[Float]] = [
            [Float](repeating: 0, count: 32_770), [1, 2, 3], [.nan, 1], [0, .infinity], [-.infinity, 0]
        ]
        for invalid in rejected {
            var filter = try SoundEqualizerFilter(settings: settings, sampleRate: 48_000, channels: 2)
            XCTAssertThrowsError(try invalid.withUnsafeBufferPointer { pcm in
                try filter.process(pcm) { _ in XCTFail("bad PCM emitted") }
            })
            XCTAssertEqual(filter.preLimiterPeak, 0)
        }
        var filter = try SoundEqualizerFilter(settings: settings, sampleRate: 48_000, channels: 2)
        try filter.finish { _ in XCTFail("empty output") }
        XCTAssertThrowsError(try filter.finish { _ in XCTFail("second finish") })
        XCTAssertThrowsError(try [Float](repeating: 0, count: 8).withUnsafeBufferPointer { pcm in
            try filter.process(pcm) { _ in XCTFail("input after finish") }
        })
    }

    func testSinkFailureAbortsTheStream() throws {
        struct Stop: Error {}
        let settings = try SoundEqualizer(gainPercent: 100, levels: flat)
        var filter = try SoundEqualizerFilter(settings: settings, sampleRate: 44_100, channels: 1)
        XCTAssertThrowsError(try [Float](repeating: 0.1, count: 512).withUnsafeBufferPointer { pcm in
            try filter.process(pcm) { _ in throw Stop() }
        }) { error in XCTAssertTrue(error is Stop) }
        XCTAssertThrowsError(try filter.finish { _ in XCTFail("aborted output") })
    }

    func testCancelledTaskDoesNotStartOrPublish() async throws {
        let task = Task.detached {
            let settings = try SoundEqualizer(gainPercent: 100, levels: [0, 0, 0, 0, 0])
            var filter = try SoundEqualizerFilter(settings: settings, sampleRate: 48_000, channels: 1)
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try [Float](repeating: 0.1, count: 512).withUnsafeBufferPointer { pcm in
                    try filter.process(pcm) { _ in throw CocoaError(.fileWriteUnknown) }
                }
                return false
            } catch is CancellationError {
                return true
            }
        }
        let cancelled = try await task.value
        XCTAssertTrue(cancelled)
    }
}
