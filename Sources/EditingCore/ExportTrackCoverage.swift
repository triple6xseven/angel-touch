// SPDX-License-Identifier: MIT

/// A union of presentation intervals. An exported track can have the correct
/// duration even when it contains a leading edit, a missing tail or a hole.
/// Keep the intervals separated until the final comparison so that small gaps
/// cannot be hidden by sample reordering or counted twice at adjacent edges.
public struct ExportTrackCoverage: Sendable {
    public enum Issue: Error, Equatable, Sendable {
        case invalidTime
        case excessiveFragmentation
    }

    /// Represents 600 Hz project ticks, 30 fps and common 44.1/48 kHz audio
    /// clocks exactly. Convert both endpoints independently on this clock.
    public static let timescale: Int32 = 28_224_000
    public static let frameTolerance = Int64(timescale) / 30

    public static func packetTolerance(sampleRate: Double, framesPerPacket: UInt32) throws -> Int64 {
        guard sampleRate.isFinite, (8_000.0...192_000.0).contains(sampleRate) else { throw Issue.invalidTime }
        // An unknown packet size must not let one large reader buffer set the
        // tolerance. The MP4 writer's AAC-LC frame has at most 1024 samples.
        let frames = framesPerPacket == 0 ? 1024 : min(1024, framesPerPacket)
        return Int64(Double(timescale) * Double(frames) / sampleRate)
    }

    /// One alternate encoder attempt for an objectively incomplete video
    /// candidate. Keep ordinary long/8K edits and non-video failures out of
    /// this bounded recovery path; never accept an incomplete candidate.
    public static func permitsVideoRetry(durationTicks: Int64, withinUHD: Bool,
                                         nativeCandidate: Bool, videoGap: Bool) -> Bool {
        withinUHD && nativeCandidate && videoGap &&
            (1...Int64(Project.timescale) * 60).contains(durationTicks)
    }

    /// One alternate source render for an exact native decoder failure on a
    /// bounded queued MP4. Do not retry arbitrary I/O, cancellation or encoder
    /// failures, and never publish an unverified replacement.
    public static func permitsQueuedDecodeRetry(domain: String, code: Int, durationTicks: Int64,
                                                withinUHD: Bool, queued: Bool) -> Bool {
        domain == "AVFoundationErrorDomain" && code == -11821 && queued && withinUHD &&
            (1...Int64(Project.timescale) * 60).contains(durationTicks)
    }

    /// CoreMedia can emit buffer-only control events without samples.
    /// Observed untimed and presentation-boundary events contribute no coverage. The native caller
    /// must corroborate the compressed interval proof with decoded pictures
    /// or verified PCM when a control candidate was encountered; no event is media.
    public struct PacketAdmission: Sendable {
        public enum Kind: Equatable, Sendable { case media, videoControlCandidate, audioControlCandidate, invalid }
        public enum Clock: Equatable, Sendable { case zero, invalidZeroStorage, presentationBoundary, other }
        /// Classify an exact presentation timestamp, without rounding it into range.
        public static func clock(value: Int64, scale: Int32, epoch: Int64,
                                 valid: Bool, numeric: Bool, expectedTicks: Int64) -> Clock {
            guard epoch == 0, expectedTicks > 0 else { return .other }
            if !valid && value == 0 && scale == 0 { return .invalidZeroStorage }
            guard numeric, valid, scale > 0, value >= 0 else { return .other }
            if value == 0 { return .zero }
            // Compare rational values exactly, even near Int64.max. A clock
            // slightly beyond the movie must not round into the valid range.
            let position = value.multipliedFullWidth(by: Int64(Project.timescale))
            let boundary = expectedTicks.multipliedFullWidth(by: Int64(scale))
            let inRange = position.high < boundary.high ||
                (position.high == boundary.high && position.low <= boundary.low)
            return inRange ? .presentationBoundary : .other
        }
        public private(set) var controlCount = 0
        public var requiresDecodedProof: Bool { controlCount > 0 }
        public init() {}
        public mutating func classify(samples: Int, bytes: Int, ready: Bool,
                                      clock: Clock, zeroDuration: Bool, video: Bool,
                                      payload: Bool, droppedFrame: Bool) -> Kind {
            if ready && samples > 0 && bytes > 0 && payload && !droppedFrame { return .media }
            guard ready, samples == 0, bytes == 0, !payload, !droppedFrame,
                  zeroDuration, controlCount < 4 else { return .invalid }
            // Both tracks can emit a zero-duration control at a valid
            // presentation boundary (including the end) or invalid zero
            // storage. These events add no coverage; independent decoded
            // pictures/PCM must still corroborate every required interval.
            guard clock != .other else { return .invalid }
            controlCount += 1
            return video ? .videoControlCandidate : .audioControlCandidate
        }
    }

    /// Interleaved signed 16-bit PCM must contain the complete claimed
    /// frames. No arbitrary buffer size or silence supplies missing samples.
    public static func pcmFrameCount(frames: Int, channels: Int, bytesPerFrame: Int,
                                     sampleBytes: Int, blockBytes: Int) throws -> Int64 {
        guard frames > 0, (1...8).contains(channels), bytesPerFrame == channels * 2 else {
            throw Issue.invalidTime
        }
        let (expected, overflow) = frames.multipliedReportingOverflow(by:bytesPerFrame)
        guard !overflow, expected == sampleBytes, expected == blockBytes else { throw Issue.invalidTime }
        return Int64(frames)
    }

    /// Independent decoded-picture proof uses exact compressed presentation
    /// timestamps. A real decoded pixel can be missing output duration metadata;
    /// in that case its duration comes exclusively from its unique packet.
    /// No duration can be inferred from adjacency or a nominal frame rate.
    public struct DecodedFrameWitness: Sendable {
        private var pending: [Int64: Int64] = [:]
        public init() {}

        public mutating func register(start: Int64, end: Int64) throws {
            guard start < end, pending[start] == nil else { throw Issue.invalidTime }
            guard pending.count < 131_072 else { throw Issue.excessiveFragmentation }
            pending[start] = end
        }

        public mutating func claim(start: Int64, decodedEnd: Int64?) throws -> Range<Int64> {
            guard let packetEnd = pending[start],
                  decodedEnd.map({ $0 > start }) ?? true else { throw Issue.invalidTime }
            pending.removeValue(forKey: start)
            // Independently reported duration can only narrow the packet span.
            return start..<min(packetEnd, decodedEnd ?? packetEnd)
        }
    }

    public let end: Int64
    public var isEmpty: Bool { spans.isEmpty }
    private(set) var spans: [Range<Int64>] = []

    public init(expectedTicks: Int64) throws {
        let factor = Int64(Self.timescale / Project.timescale)
        let (duration, overflow) = expectedTicks.multipliedReportingOverflow(by: factor)
        guard expectedTicks > 0, !overflow else { throw Issue.invalidTime }
        end = duration
    }

    /// Accept decode-order delivery (e.g. H.264 B-frames) without retaining a
    /// timestamp for each sample. A contiguous stream uses just one interval.
    public mutating func record(start: Int64, end: Int64) throws {
        guard start < end else { throw Issue.invalidTime }
        var lower = max(0, start)
        var upper = min(self.end, end)
        guard lower < upper else { return }

        var first = 0
        var limit = spans.count
        while first < limit {
            let middle = first + (limit - first) / 2
            if spans[middle].upperBound < lower { first = middle + 1 }
            else { limit = middle }
        }
        var next = first
        while next < spans.count, spans[next].lowerBound <= upper {
            lower = min(lower, spans[next].lowerBound)
            upper = max(upper, spans[next].upperBound)
            next += 1
        }
        if next == first {
            guard spans.count < 131_072 else { throw Issue.excessiveFragmentation }
            spans.insert(lower..<upper, at: first)
        } else {
            spans[first] = lower..<upper
            if next > first + 1 { spans.removeSubrange((first + 1)..<next) }
        }
    }

    /// Only required media matters. Encoder-generated silence in intentional
    /// gaps is legal. Each required run must overlap real data and has one
    /// shared tolerance budget across its leading, internal and trailing gaps.
    public func firstMissing(in required: Self, tolerance: Int64) throws -> Range<Int64>? {
        guard required.end == end, tolerance >= 0 else { throw Issue.invalidTime }
        var index = 0
        for run in required.spans {
            var position = run.lowerBound
            var remaining = tolerance
            var overlapped = false
            while index < spans.count, spans[index].upperBound <= position { index += 1 }
            while index < spans.count, spans[index].lowerBound < run.upperBound {
                let found = spans[index]
                if position < found.lowerBound {
                    let missing = found.lowerBound - position
                    if missing > remaining { return position..<found.lowerBound }
                    remaining -= missing
                }
                overlapped = true
                position = min(run.upperBound, found.upperBound)
                if position == run.upperBound { break }
                index += 1
            }
            if !overlapped || run.upperBound - position > remaining {
                return position..<run.upperBound
            }
        }
        return nil
    }
}
