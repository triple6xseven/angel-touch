// SPDX-License-Identifier: MIT
import Foundation

/// A deliberately narrow source-clock retry for the measured 16 kHz mono
/// PCM WAV case. It never interprets absent source data as a gap and does
/// not change the normal decoder for unsupported graphs or long projects.
public struct ExactWAVTimeline: Sendable {
    public struct Segment: Equatable, Sendable {
        public let sourceID: UUID
        public let lane: Int32
        public let source: Range<Int64>
        public let target: Range<Int64>

        public init(sourceID: UUID, lane: Int32, source: Range<Int64>, target: Range<Int64>) {
            self.sourceID = sourceID; self.lane = lane; self.source = source; self.target = target
        }
    }

    public static let maximumFrames: Int64 = 48_000 * 60
    public static let maximumSegments = 16
    public let duration: Int64
    public let segments: [Segment]

    public init?(duration: Int64, segments: [Segment], sourceLengths: [UUID: Int64]) {
        guard duration > 0, duration <= Self.maximumFrames, !segments.isEmpty,
              segments.count <= Self.maximumSegments else { return nil }
        var merged: [Segment] = []
        for new in segments.sorted(by: {
            if $0.lane != $1.lane { return $0.lane < $1.lane }
            return $0.target.lowerBound < $1.target.lowerBound
        }) {
            guard new.source.lowerBound >= 0, !new.source.isEmpty,
                  let length = sourceLengths[new.sourceID], length <= 16_000 * 28_800,
                  new.source.upperBound <= length, new.target.lowerBound >= 0,
                  !new.target.isEmpty, new.target.upperBound <= duration,
                  Self.validRate(new) else { return nil }
            if let last = merged.last, last.lane == new.lane {
                guard last.target.upperBound <= new.target.lowerBound else { return nil }
                // A purely editorial split must not restart spectral state.
                if last.sourceID == new.sourceID, last.source.upperBound == new.source.lowerBound,
                   last.target.upperBound == new.target.lowerBound,
                   Int64(last.source.count) * Int64(new.target.count) == Int64(new.source.count) * Int64(last.target.count) {
                    let joined = Segment(sourceID: last.sourceID, lane: last.lane,
                                         source: last.source.lowerBound..<new.source.upperBound,
                                         target: last.target.lowerBound..<new.target.upperBound)
                    merged[merged.count - 1] = joined
                    continue
                }
            }
            merged.append(new)
        }
        self.duration = duration
        self.segments = merged
    }

    private static func validRate(_ segment: Segment) -> Bool {
        let count = Int64(segment.source.count) * 3
        let target = Int64(segment.target.count)
        return count <= target * 4 && target <= count * 4
    }
}

/// Fixed-order, bounded stereo producer shared by native retries and tests.
public struct ExactWAVTimelineStream: Sendable {
    private let graph: ExactWAVTimeline
    private let preserve: Bool
    private let renderers: [DeterministicPCMRenderer]
    private var pitch: [PitchPreservingPCMStream]
    public private(set) var cursor: Int64 = 0
    private var failed = false

    public init(graph: ExactWAVTimeline, preserve: Bool) throws {
        self.graph = graph; self.preserve = preserve
        let built = try graph.segments.map { segment in
            let canonical: Range<Int64> = 0..<(Int64(segment.source.count) * 3)
            guard let span = DeterministicPCMSpan(source: segment.source, sourceSupport: segment.source,
                timeline: preserve ? canonical : segment.target, sampleRate: 16_000, channels: 1) else {
                throw PitchPreservingPCMStream.Failure.invalidState
            }
            return DeterministicPCMRenderer(span: span)
        }
        renderers = built
        if preserve {
            pitch = try graph.segments.enumerated().map { index, segment in
                guard let island = PitchPCMIsland(assetID: segment.sourceID,
                    source: built[index].span.timeline, timeline: segment.target) else {
                    throw PitchPreservingPCMStream.Failure.invalidState
                }
                return try PitchPreservingPCMStream(island: island,
                    maximumInputMagnitude: built[index].maximumOutputMagnitude)
            }
        } else { pitch = [] }
    }

    public mutating func render(_ range: Range<Int64>,
        read: (UUID, Range<Int64>) throws -> [Float]) throws -> [Float] {
        guard !failed else { throw PitchPreservingPCMStream.Failure.invalidState }
        guard range.lowerBound == cursor, !range.isEmpty, range.upperBound <= graph.duration,
              range.count <= 4096 else { throw PitchPreservingPCMStream.Failure.invalidRequest }
        do { return try produce(range, read: read) }
        catch { failed = true; throw error }
    }

    private mutating func produce(_ range: Range<Int64>,
        read: (UUID, Range<Int64>) throws -> [Float]) throws -> [Float] {
        var mixed = [Double](repeating: 0, count: range.count * 2)
        for (index, segment) in graph.segments.enumerated() {
            let low = max(range.lowerBound, segment.target.lowerBound)
            let high = min(range.upperBound, segment.target.upperBound)
            guard low < high else { continue }
            let renderer = renderers[index]
            func source(_ span: Range<Int64>) throws -> [Float] { try read(segment.sourceID, span) }
            let pcm: [Float]
            if preserve {
                guard pitch[index].emittedFrames == low - segment.target.lowerBound
                else { throw PitchPreservingPCMStream.Failure.invalidState }
                pcm = try pitch[index].renderNext(maxFrames: Int(high - low)) { canonical in
                    try renderer.render(canonical, read: source)
                }
            } else { pcm = try renderer.render(low..<high, read: source) }
            for i in pcm.indices { mixed[Int(low - range.lowerBound) * 2 + i] += Double(pcm[i]) }
        }
        if range.upperBound == graph.duration, preserve, !pitch.allSatisfy(\.isComplete) {
            throw PitchPreservingPCMStream.Failure.invalidState
        }
        cursor = range.upperBound
        // Only the final timeline mix clips. Uncovered authored gaps are zero.
        return mixed.map { Float(max(-1, min(1, $0))) }
    }
}
