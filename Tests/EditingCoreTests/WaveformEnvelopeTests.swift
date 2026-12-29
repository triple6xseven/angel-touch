// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class WaveformEnvelopeTests: XCTestCase {
    private func builder() throws -> WaveformEnvelope.Accumulator {
        let tile = try XCTUnwrap(WaveformEnvelope.Tile(source: 800..<825, binTicks: 10))
        return WaveformEnvelope.Accumulator(tile: tile)
    }

    func testAntiPhaseSilencePartialBinAndTrim() throws {
        var builder = try builder()
        // 10 frames of anti-phase stereo, 10 silent, 5 full-scale.
        // Loud pre-roll and post-roll must stay outside the measured span.
        var samples = [Int16.min, Int16.min]
        for _ in 0..<10 { samples += [16_384, -16_384] }
        samples += [Int16](repeating: 0, count: 20)
        samples += [Int16](repeating: .min, count: 12)
        try samples.withUnsafeBufferPointer {
            try builder.append($0, channels: 2, sampleRate: 600, first: -1.0 / 600,
                               output: 0..<(25.0 / 600))
        }
        let result = builder.finish()
        XCTAssertEqual(result.levels.count, 3)
        XCTAssertEqual(result.tile.sourceRange(at: 2), 820..<825)
        XCTAssertNil(result.tile.sourceRange(at: 3))
        XCTAssertEqual(result.levels[0]?.peak, 0.5)
        XCTAssertEqual(result.levels[0]?.rms, 0.5)
        XCTAssertEqual(result.levels[1]?.peak, 0)
        XCTAssertEqual(result.levels[2]?.peak, 1)
    }

    func testFractionalSampleTrimsExcludePaddedPeaksAndPreserveBothEnds() throws {
        // At 16 kHz, ticks 143 and 181 lie 1/3 and 2/3 of the way
        // through a frame. Rounding the reader range inward can lose more
        // than half a frame at both ends. Include only timestamps inside
        // the actual trim, even if an adjacent sample has maximum energy.
        let tile = try XCTUnwrap(WaveformEnvelope.Tile(source: 143..<181, binTicks: 1))
        XCTAssertEqual(tile.readRange, 142..<182)
        for rate in [16_000, 22_050, 32_000, 44_100, 48_000] {
            let from = (Int(tile.readRange.lowerBound) * rate + 599) / 600
            let to = Int(tile.readRange.upperBound) * rate / 600
            let first = (143 * rate + 599) / 600
            let past = (181 * rate + 599) / 600
            var samples = [Int16](repeating: .min, count: to - from)
            for i in first..<past { samples[i - from] = 0 }
            samples[first - from] = 8_192
            samples[past - from - 1] = -16_384
            var builder = WaveformEnvelope.Accumulator(tile: tile)
            let hz = Double(rate)
            let start = Double(from) / hz - 143.0 / 600
            let end = Double(to) / hz - 143.0 / 600
            try samples.withUnsafeBufferPointer {
                try builder.append($0, channels: 1, sampleRate: hz, first: start, output: start..<end)
            }
            let result = builder.finish()
            XCTAssertEqual(result.levels.count, 38)
            XCTAssertEqual(result.levels[0]?.peak, 0.25, "First at \(rate) Hz")
            XCTAssertEqual(result.levels[37]?.peak, 0.5, "Last at \(rate) Hz")
            XCTAssertTrue(result.levels[1..<37].allSatisfy { $0?.peak == 0 }, "Middle at \(rate) Hz")
        }
        let maxTick = Int64.max
        let first = try XCTUnwrap(WaveformEnvelope.Tile(source: 0..<1, binTicks: 1))
        let last = try XCTUnwrap(WaveformEnvelope.Tile(source: (maxTick - 1)..<maxTick, binTicks: 1))
        XCTAssertEqual(first.readRange, 0..<2)
        XCTAssertEqual(last.readRange, (maxTick - 2)..<maxTick)
    }

    func testMissingSampleInsideFractionalBinIsStillUnknown() throws {
        let tile = try XCTUnwrap(WaveformEnvelope.Tile(source: 0..<3, binTicks: 1))
        var builder = WaveformEnvelope.Accumulator(tile: tile)
        let rate = 44_100.0
        try [Int16](repeating: 0, count: 100).withUnsafeBufferPointer {
            try builder.append($0, channels: 1, sampleRate: rate, first: 0, output: 0..<1)
        }
        // Frame 100 is absent, though all decoded samples are digital silence.
        try [Int16](repeating: 0, count: 120).withUnsafeBufferPointer {
            try builder.append($0, channels: 1, sampleRate: rate, first: 101 / rate, output: 0..<1)
        }
        let levels = builder.finish().levels
        XCTAssertEqual(levels[0]?.peak, 0)
        XCTAssertNil(levels[1])
        XCTAssertEqual(levels[2]?.peak, 0)
    }

    func testTimeGapsOverlapAndMissingMappingAreUnknown() throws {
        var builder = try builder()
        try [Int16](repeating: 0, count: 10).withUnsafeBufferPointer { pcm in
            for offset in [0.0, 0, 11, 21] {
                try builder.append(pcm, channels: 1, sampleRate: 600, first: offset / 600,
                                   output: 0..<(25.0 / 600))
            }
        }
        // An overlapping buffer cannot fill the missing frame at tick 10.
        let result = builder.finish()
        XCTAssertEqual(result.levels[0]?.peak, 0)
        XCTAssertNil(result.levels[1])
        XCTAssertEqual(result.levels[2]?.peak, 0)
        builder.markMissing((19.5 / 600)..<(20.5 / 600))
        XCTAssertNil(builder.finish().levels[2])
    }

    func testNoPCMIsNotSilenceAndMalformedBuffersFail() throws {
        var builder = try builder()
        XCTAssertTrue(builder.finish().levels.allSatisfy { $0 == nil })
        try [Int16](repeating: 0, count: 5).withUnsafeBufferPointer { pcm in
            XCTAssertThrowsError(try builder.append(pcm, channels: 2, sampleRate: 600, first: 0, output: 0..<1))
            XCTAssertThrowsError(try builder.append(pcm, channels: 1, sampleRate: .infinity, first: 0, output: 0..<1))
        }
    }

    func testSourceTilesReuseAcrossLanesAndRespectTrimSplitAndVelocity() throws {
        let asset = UUID()
        var clip = Clip(assetID: asset, sourceStartTicks: 40, sourceDurationTicks: 120, timelineStartTicks: 600)
        let map = try XCTUnwrap(clip.timeMap)
        let first = WaveformEnvelope.tiles(map: map, visible: 600..<720, width: 240)
        XCTAssertEqual(first.map(\.source), [40..<160])
        clip.track = 2
        clip.timelineStartTicks = 900
        XCTAssertEqual(first, WaveformEnvelope.tiles(map: try XCTUnwrap(clip.timeMap),
                                                      visible: 900..<1020, width: 240))
        clip.sourceDurationTicks = 60
        XCTAssertEqual(WaveformEnvelope.tiles(map: try XCTUnwrap(clip.timeMap),
                                             visible: 900..<1020, width: 120).map(\.source), [40..<100])
        let ramp = try XCTUnwrap(ClipTimeMap(sourceStart: 40, sourceDuration: 120, timelineStart: 600,
            timelineDuration: 120, knots: [.init(timelineOffset: 0, sourceOffset: 0),
                .init(timelineOffset: 60, sourceOffset: 30), .init(timelineOffset: 120, sourceOffset: 120)]))
        XCTAssertEqual(ramp.timelineRange(forSourceRange: 40..<70), 600..<660)
        XCTAssertEqual(ramp.timelineRange(forSourceRange: 70..<160), 660..<720)
        XCTAssertTrue(WaveformEnvelope.tiles(map: ramp, visible: 720..<800, width: 200).isEmpty)
    }

    func testPanReusesSourceGridAtDoubleSpeedAndClipsTerminalTile() throws {
        let clip = Clip(assetID: UUID(), sourceStartTicks: 1_000, sourceDurationTicks: 12_000,
                        timelineStartTicks: 400, track: 1, playbackSpeed: .double)
        let map = try XCTUnwrap(clip.timeMap)
        let left = WaveformEnvelope.tiles(map: map, visible: 700..<900, width: 6_000)
        let right = WaveformEnvelope.tiles(map: map, visible: 710..<910, width: 6_000)
        XCTAssertEqual(left, right)
        XCTAssertEqual(left.map(\.source), [1_024..<2_048])
        XCTAssertEqual(map.timelineRange(forSourceRange: try XCTUnwrap(left.first).source), 412..<924)
        let last = WaveformEnvelope.tiles(map: map, visible: 6_399..<6_401, width: 6_000)
        XCTAssertEqual(last.last?.source.upperBound, 13_000)
        XCTAssertTrue(WaveformEnvelope.tiles(map: map, visible: 6_400..<6_401, width: 6_000).isEmpty)
    }

    func testViewportIsBoundedAtExtremeDurations() throws {
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 0, sourceDuration: .max,
                                          timelineStart: 0, timelineDuration: .max))
        let tiles = WaveformEnvelope.tiles(map: map, visible: 0..<Int64.max, width: 300)
        XCTAssertFalse(tiles.isEmpty)
        XCTAssertLessThanOrEqual(tiles.count, WaveformEnvelope.maximumTiles)
        XCTAssertEqual(tiles.first?.source.lowerBound, 0)
        XCTAssertEqual(tiles.last?.source.upperBound, Int64.max)
        for tile in tiles {
            XCTAssertLessThanOrEqual(tile.count, 256)
            XCTAssertLessThanOrEqual(tile.source.count, 18_000)
        }
        XCTAssertNil(WaveformEnvelope.Tile(source: 0..<257, binTicks: 1))
        XCTAssertNil(WaveformEnvelope.Tile(source: 0..<1, binTicks: 0))
        XCTAssertNil(WaveformEnvelope.Tile(source: -1..<1, binTicks: 1))
        XCTAssertTrue(WaveformEnvelope.tiles(map: map, visible: 0..<1, width: .nan).isEmpty)
    }

    func testOneHourPhoneOverviewHasAFixedDecodeBudgetAndHonestGaps() throws {
        let hour: Int64 = 3_600 * Int64(Project.timescale)
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 0, sourceDuration: hour,
                                           timelineStart: 0, timelineDuration: hour))
        let tiles = WaveformEnvelope.tiles(map: map, visible: 0..<hour, width: 320)
        XCTAssertLessThanOrEqual(tiles.reduce(0) { $0 + $1.readRange.count }, 90 * Int(Project.timescale))
        XCTAssertEqual(tiles.first?.source.lowerBound, 0)
        XCTAssertEqual(tiles.last?.source.upperBound, hour)
        XCTAssertGreaterThan(tiles.count, 2)
        for (lhs, rhs) in zip(tiles, tiles.dropFirst()) {
            XCTAssertLessThan(lhs.source.upperBound, rhs.source.lowerBound)
        }
        // Every bin denotes only its own decoded window, not the gap up to the next probe.
        for tile in tiles {
            XCTAssertEqual(tile.sourceRange(at: 0)?.lowerBound, tile.source.lowerBound)
            XCTAssertEqual(tile.sourceRange(at: tile.count - 1)?.upperBound, tile.source.upperBound)
        }
    }

    func testSparseProbesIncludeVisibleEdgesOfFastTrimWithoutDecodingOffscreen() throws {
        let clip = Clip(assetID: UUID(), sourceStartTicks: 1_003, sourceDurationTicks: 8_640_000,
                        timelineStartTicks: 57, playbackSpeed: .quadruple)
        let map = try XCTUnwrap(clip.timeMap)
        let viewport: Range<Int64> = 100_081..<446_957
        let actual = try XCTUnwrap(map.sourceRange(forTimelineRange: viewport))
        let tiles = WaveformEnvelope.tiles(map: map, visible: viewport, width: 2_000)
        XCTAssertEqual(tiles.first?.source.lowerBound, actual.lowerBound)
        XCTAssertEqual(tiles.last?.source.upperBound, actual.upperBound)
        XCTAssertEqual(tiles, WaveformEnvelope.tiles(map: map, visible: viewport, width: 2_000))
        XCTAssertLessThanOrEqual(tiles.reduce(0) { $0 + $1.readRange.count }, 90 * Int(Project.timescale))
        XCTAssertTrue(tiles.allSatisfy { $0.source.lowerBound >= actual.lowerBound &&
            $0.source.upperBound <= actual.upperBound && map.timelineRange(forSourceRange: $0.source) != nil })
    }

    func testReadBudgetIncludesContextAtThresholdAndHugeOrigins() throws {
        for length: Int64 in [53_980, 54_000, 54_001, 2_160_000, 8_640_000] {
            for origin: Int64 in [0, 1, 17_999, Int64.max - length] {
                let map = try XCTUnwrap(ClipTimeMap(sourceStart: origin, sourceDuration: length,
                                                    timelineStart: 0, timelineDuration: length))
                for width in [44.0, 320, 384, 1_024, 8_192] {
                    let tiles = WaveformEnvelope.tiles(map: map, visible: 0..<length, width: width)
                    XCTAssertFalse(tiles.isEmpty)
                    XCTAssertLessThanOrEqual(tiles.count, WaveformEnvelope.maximumTiles)
                    XCTAssertLessThanOrEqual(tiles.reduce(0) { $0 + $1.readRange.count }, 54_000)
                    XCTAssertEqual(tiles.first?.source.lowerBound, origin)
                    XCTAssertEqual(tiles.last?.source.upperBound, origin + length)
                    for (left, right) in zip(tiles, tiles.dropFirst()) {
                        XCTAssertLessThanOrEqual(left.source.upperBound, right.source.lowerBound)
                    }
                    if length == 54_000, width >= 320 {
                        // Do not discard half the budget when the first or
                        // last underlying grid cell has only one source tick.
                        XCTAssertGreaterThan(tiles.reduce(0) { $0 + $1.source.count }, 53_900)
                    }
                }
            }
        }
    }

    func testSparseOverviewPreservesNarrowEdgeAttacksAtNonIntegralSpeed() throws {
        // At 3.5x the viewport can begin less than a project tick before a
        // grid boundary. An isolated one-tick probe could project to nil.
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 1, sourceDuration: 2_520_000,
                                            timelineStart: 0, timelineDuration: 720_000))
        let visible: Range<Int64> = 25_714..<514_286
        let actual = try XCTUnwrap(map.sourceRange(forTimelineRange: visible))
        for width in [8.0, 384] {
            let tiles = WaveformEnvelope.tiles(map: map, visible: visible, width: width)
            let first = try XCTUnwrap(tiles.first)
            let last = try XCTUnwrap(tiles.last)
            XCTAssertEqual(first.source.lowerBound, actual.lowerBound)
            XCTAssertEqual(last.source.upperBound, actual.upperBound)
            XCTAssertGreaterThan(first.source.count, 1_000)
            XCTAssertGreaterThan(last.source.count, 1_000)
            XCTAssertTrue(tiles.allSatisfy { map.timelineRange(forSourceRange: $0.source) != nil })
            XCTAssertLessThanOrEqual(tiles.reduce(0) { $0 + $1.readRange.count }, 54_000)
        }
    }

    func testFastTrimNearTileBoundaryCannotDropFirstAudibleBin() throws {
        // A 4x clip begins one source tick before the implementation's grid.
        // A one-tick partial tile would round to an empty project interval.
        let clip = Clip(assetID: UUID(), sourceStartTicks: 1_023, sourceDurationTicks: 16,
                        timelineStartTicks: 300, playbackSpeed: .quadruple)
        let map = try XCTUnwrap(clip.timeMap)
        let tiles = WaveformEnvelope.tiles(map: map, visible: 300..<304, width: 400)
        let first = try XCTUnwrap(tiles.first)
        let range = try XCTUnwrap(first.sourceRange(at: 0))
        XCTAssertEqual(range, 1_023..<1_027)
        XCTAssertEqual(map.timelineRange(forSourceRange: range), 300..<301)
        var builder = WaveformEnvelope.Accumulator(tile: first)
        try [Int16.min, 0, 0, 0].withUnsafeBufferPointer {
            try builder.append($0, channels: 1, sampleRate: 600, first: 0, output: 0..<(4.0 / 600))
        }
        XCTAssertEqual(builder.finish().levels[0]?.peak, 1)
    }

    func testNarrowOverviewLimitsDecodeWorkAndPreservesBothEnds() throws {
        let map = try XCTUnwrap(ClipTimeMap(sourceStart: 0, sourceDuration: 7_200_000,
                                          timelineStart: 0, timelineDuration: 7_200_000))
        let tiles = WaveformEnvelope.tiles(map: map, visible: 0..<7_200_000, width: 44)
        XCTAssertLessThanOrEqual(tiles.count, 4)
        XCTAssertEqual(tiles.first?.source.lowerBound, 0)
        XCTAssertEqual(tiles.last?.source.upperBound, 7_200_000)
        XCTAssertLessThanOrEqual(tiles.reduce(0) { $0 + $1.source.count }, 4 * 18_000)
    }
}
