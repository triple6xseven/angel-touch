// SPDX-License-Identifier: MIT
import Foundation

/// Source measurements only. Playback gain and fades belong to the mix,
/// not this reusable cache. A nil level is unmeasured, never digital silence.
public struct WaveformEnvelope: Equatable, Sendable {
    public struct Level: Equatable, Sendable {
        public let peak: Float
        public let rms: Float
    }

    public struct Tile: Hashable, Sendable {
        public let source: Range<Int64>
        public let binTicks: Int64
        public let count: Int

        public init?(source: Range<Int64>, binTicks: Int64) {
            guard source.lowerBound >= 0, !source.isEmpty, (1...18_000).contains(binTicks) else { return nil }
            let length = source.upperBound - source.lowerBound
            guard length <= 18_000, length <= 256 * binTicks else { return nil }
            self.source = source
            self.binTicks = binTicks
            self.count = Int((length - 1) / binTicks) + 1
        }

        /// A 600 Hz boundary can fall between PCM frames. Read one tick
        /// of context on each side so inward frame rounding cannot create
        /// a gap at the cut. Only source itself may contribute measurements.
        public var readRange: Range<Int64> {
            let start = max(0, source.lowerBound - 1)
            let end = source.upperBound == .max ? Int64.max : source.upperBound + 1
            return start..<end
        }

        public func sourceRange(at index: Int) -> Range<Int64>? {
            guard (0..<count).contains(index) else { return nil }
            let start = source.lowerBound + Int64(index) * binTicks
            return start..<(start + min(binTicks, source.upperBound - start))
        }
    }

    public let tile: Tile
    public let levels: [Level?]
    public static let maximumTiles = 32
    // At most 90 seconds of requested reader windows per visible strip,
    // including boundary context. Native codec pre-roll and seek cost vary.
    public static let maximumOverviewTicks = Int64(Project.timescale) * 90

    /// Quantize on a source grid so small pans share cached samples. Clip
    /// boundaries cut the outer tiles: no pre-trim peaks leak into a split.
    /// At an extreme overview sample evenly spaced windows across the visible
    /// range and leave the rest unknown. Zooming in fills those gaps.
    public static func tiles(map: ClipTimeMap, visible: Range<Int64>, width: Double) -> [Tile] {
        let start = max(visible.lowerBound, map.timelineStart)
        let end = min(visible.upperBound, map.timelineEnd)
        guard width.isFinite, width > 0, start < end,
              let firstSample = map.sourceSample(atTimelineTick: start),
              let lastSample = map.sourceSample(atTimelineTick: end - 1) else { return [] }
        let source = map.sourceRange(forTimelineRange: start..<end)
        let lower = min(source?.lowerBound ?? firstSample, firstSample, lastSample)
        let upper = max(source?.upperBound ?? firstSample + 1, firstSample + 1, lastSample + 1)
        let desired = max(Double(map.sourceDuration) / width * 1.5,
                          Double(upper - lower) / 2_048, map.isUnitSpeed ? 1 : 4)
        let scales: [Int64] = [1, 2, 4, 8, 15, 30, 60, 120, 240, 600, 1_200, 3_000, 6_000, 9_000]
        let step = scales.first { Double($0) >= desired } ?? 18_000
        let span = min(256, 18_000 / step) * step
        // At non-unit speed the leading source fragment of an absolute
        // grid can project to zero timeline ticks. Align that grid to the
        // clip's first sample so an attack at a trimmed edge survives 4x.
        let origin = map.isUnitSpeed ? 0 : map.sourceStart % step
        let first = (lower - origin) / span, last = (upper - 1 - origin) / span
        // A narrow overview should not trigger 16 minutes of decoding for
        // every small clip. Sample both ends, then at most one tile per 12pt.
        let visibleWidth = width * (Double(end - start) / Double(map.timelineDuration))
        let budget = Int64(max(2, min(Double(maximumTiles), ceil(visibleWidth / 12))))
        let count = min(budget, last - first + 1)
        let selected: [Tile] = (0..<count).compactMap { index in
            // span >= 256 and index < 32 bound the full product even at Int64.max.
            let slot = first + (last - first) * index / max(1, count - 1)
            let base = origin + slot * span
            let stop = base + min(span, map.sourceEnd - base)
            return Tile(source: max(map.sourceStart, base)..<stop, binTicks: step)
        }
        let total = selected.reduce(0) { $0 + $1.readRange.count }
        guard total > Int(maximumOverviewTicks) || count < last - first + 1 else { return selected }

        // Budget decoder context for each probe, even at clip boundaries.
        // Keep the outside windows pinned to the visible edges. A narrow
        // sliver at the edge of a grid cell may collapse to zero timeline
        // ticks at 4x, so let its probe cross that grid line. Clamp each
        // interior probe around its stable grid center, reserving room for
        // every later probe and never re-measuring a neighbouring interval.
        guard !selected.isEmpty else { return [] }
        let n = Int64(selected.count)
        let allowance = maximumOverviewTicks / n - 2
        let probe = min(span, allowance, (upper - lower) / n)
        var previousEnd = lower
        return selected.enumerated().compactMap { index, tile in
            let latest = upper - (n - Int64(index)) * probe
            let length = tile.source.upperBound - tile.source.lowerBound
            let center = tile.source.lowerBound + (length - probe) / 2
            let position: Int64
            if index == 0 { position = lower }
            else if index == selected.count - 1 { position = latest }
            else { position = max(previousEnd, min(center, latest)) }
            previousEnd = position + probe
            return Tile(source: position..<previousEnd, binTicks: min(tile.binTicks, probe))
        }
    }

    /// Streaming, interleaved signed 16-bit little-endian PCM. Times are relative to
    /// the tile's source start. No sample storage survives append().
    public struct Accumulator {
        private struct Bin {
            var peak = 0
            var squares = 0.0
            var samples = 0
            var coverage = 0.0
            var missing = false
        }

        public enum Issue: Error { case malformedPCM }
        private let tile: Tile
        private let length: Double
        private let step: Double
        private var bins: [Bin]
        private var cursor = 0.0
        private var rate = 0.0
        private var channelCount = 0

        public init(tile: Tile) {
            self.tile = tile
            self.length = Double(tile.source.upperBound - tile.source.lowerBound) / Double(Project.timescale)
            self.step = Double(tile.binTicks) / Double(Project.timescale)
            self.bins = Array(repeating: Bin(), count: tile.count)
        }

        /// A hole in the track's edit list remains unknown even if the native
        /// reader returns zero-filled PCM spanning the hole.
        public mutating func markMissing(_ range: Range<Double>) {
            let lower = max(0, range.lowerBound), upper = min(length, range.upperBound)
            guard lower < upper else { return }
            for index in Int(lower / step)..<min(tile.count, Int(ceil(upper / step))) {
                let start = max(lower, Double(index) * step)
                let end = min(upper, Double(index + 1) * step)
                if end - start > 1e-8 { bins[index].missing = true }
            }
        }

        public mutating func append(_ pcm: UnsafeBufferPointer<Int16>, channels: Int, sampleRate: Double,
                                    first: Double, output: Range<Double>) throws {
            try Task.checkCancellation()
            guard (1...8).contains(channels), sampleRate.isFinite, (600...384_000).contains(sampleRate),
                  first.isFinite, output.lowerBound.isFinite, output.upperBound.isFinite,
                  pcm.count <= 4_194_304, pcm.count > 0, pcm.count.isMultiple(of: channels),
                  rate == 0 || (rate == sampleRate && channels == channelCount) else { throw Issue.malformedPCM }
            rate = sampleRate
            channelCount = channels
            let frames = pcm.count / channels
            let lower = max(cursor, output.lowerBound, first)
            let upper = min(length, output.upperBound, first + Double(frames) / sampleRate)
            guard lower < upper else { return }
            if lower - cursor > 0.5 / sampleRate + 1e-8 { markMissing(cursor..<lower) }

            func frame(_ seconds: Double) -> Int {
                let position = (seconds - first) * sampleRate
                return Int(min(Double(frames), max(0, ceil(position - 1e-7))))
            }
            for index in Int(lower / step)..<min(tile.count, Int(ceil(upper / step))) {
                try Task.checkCancellation()
                let lo = max(lower, Double(index) * step)
                let hi = min(upper, Double(index + 1) * step)
                guard lo < hi else { continue }
                let a = frame(lo) * channels, b = frame(hi) * channels
                var peak = bins[index].peak
                var squares = bins[index].squares
                for offset in a..<b {
                    if offset.isMultiple(of: 16_384) { try Task.checkCancellation() }
                    let magnitude = abs(Int(Int16(littleEndian: pcm[offset])))
                    peak = max(peak, magnitude)
                    squares += Double(magnitude * magnitude)
                }
                bins[index].coverage += hi - lo
                bins[index].peak = peak
                bins[index].squares = squares
                bins[index].samples += b - a
            }
            cursor = upper
        }

        public func finish() -> WaveformEnvelope {
            let levels = bins.enumerated().map { index, bin -> Level? in
                let seconds = min(length, Double(index + 1) * step) - Double(index) * step
                guard !bin.missing, bin.samples > 0, rate > 0,
                      abs(bin.coverage - seconds) <= 0.5 / rate + 1e-8,
                      abs(Double(bin.samples / channelCount) - seconds * rate) <= 1.00001
                else { return nil }
                return Level(peak: Float(bin.peak) / 32_768,
                             rms: Float(sqrt(bin.squares / Double(bin.samples))) / 32_768)
            }
            return WaveformEnvelope(tile: tile, levels: levels)
        }
    }
}
