// SPDX-License-Identifier: MIT
import Foundation

/// Exact half-open source time, never timeline time. Stable across replanning.
public struct DirectorRange: Equatable, Hashable, Sendable {
    public let start: Int64
    public let end: Int64
    public var duration: Int64 { end - start }

    public init?(start: Int64, end: Int64) {
        guard start >= 0, end > start else { return nil }
        self.start = start
        self.end = end
    }

    public func overlaps(_ other: Self) -> Bool { start < other.end && other.start < end }
    public func contains(_ other: Self) -> Bool { start <= other.start && other.end <= end }
    public func contains(_ tick: Int64) -> Bool { start <= tick && tick < end }
    public func intersection(_ other: Self) -> Self? {
        Self(start: max(start, other.start), end: min(end, other.end))
    }
}

/// A source identity is completed by the native collector's validated file key.
/// The pure core takes a single exact forward source slice, not a file path.
public struct DirectorScope: Equatable, Hashable, Sendable {
    public let assetID: UUID
    public let clipID: UUID
    public let range: DirectorRange

    public init?(asset: MediaAsset, clip: Clip) {
        let (end, overflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard asset.id == clip.assetID, asset.kind == .video, clip.track == 0,
              !clip.reversed, clip.playbackSpeed == nil, clip.velocityPlan == nil,
              !overflow, end <= asset.durationTicks,
              let range = DirectorRange(start: clip.sourceStartTicks, end: end),
              range.duration <= Int64(Project.timescale) * 900 else { return nil }
        self.assetID = asset.id
        self.clipID = clip.id
        self.range = range
    }

    /// Convert a small source-relative observation exactly once. An end
    /// boundary is allowed only for a range, never for a measured point.
    public func tick(_ seconds: Double, endpoint: Bool = false) -> Int64? {
        let length = Double(range.duration) / Double(Project.timescale)
        guard seconds.isFinite, seconds >= 0, seconds <= length, endpoint || seconds < length,
              let offset = Int64(exactly: (seconds * Double(Project.timescale)).rounded()),
              offset >= 0, offset <= range.duration, endpoint || offset < range.duration
        else { return nil }
        return range.start + offset
    }
}

/// Visual cut candidates are bracketed by actual decoded frames, not
/// frame-accurate semantic shot boundaries or events. Quality is observed
/// clipped-luminance share, not subjective attractiveness.
public struct DirectorVisualSample: Equatable, Sendable {
    public let tick: Int64
    public let clippedLumaFraction: Double
    public let lumaSpread: Double
    public init?(tick: Int64, clippedLumaFraction: Double, lumaSpread: Double) {
        guard tick >= 0, clippedLumaFraction.isFinite, (0...1).contains(clippedLumaFraction),
              lumaSpread.isFinite, (0...1).contains(lumaSpread) else { return nil }
        self.tick = tick
        self.clippedLumaFraction = clippedLumaFraction
        self.lumaSpread = lumaSpread
    }
}

public enum DirectorChannel: String, CaseIterable, Hashable, Sendable {
    case audioEnergy, motion, gameText, speech, beat, visualQuality
}

/// Half-second observation coverage. Missing bins mean no observation, not
/// silence, no speech, no beat, or a zero-valued signal. A known bin is still
/// not a claim that every instant in that interval was measured.
public struct DirectorCoverage: Equatable, Sendable {
    public let channel: DirectorChannel
    public let observedBins: Int
    public let totalBins: Int
    public let unknown: [DirectorRange]
}

public enum DirectorSpeechOrigin: String, Equatable, Sendable {
    case unknown, storedCaptions, finalLocalSegments
}

public struct DirectorEvidence: Equatable, Sendable {
    public static let version = 2
    public let scope: DirectorScope
    public let tape: EvidenceTape
    public let speech: [DirectorRange]
    public let clippedSpeech: [DirectorRange]
    public let speechOrigin: DirectorSpeechOrigin
    public let rawSpeech: DirectorSpeechEvidence?
    public let confirmedSpeechBinding: DirectorSpeechCaptionBinding?
    public let beats: [Int64]
    public let discontinuities: [DirectorRange]
    public let quality: [DirectorVisualSample]
    public let coverage: [DirectorCoverage]

    /// Use the same immutable scalar tape as the established rankers.
    /// No source decode, ranker call, fabricated speech/beat, or persistence.
    public init?(scope: DirectorScope, tape: EvidenceTape, captions: [CaptionCue]?,
                 rawSpeech: DirectorSpeechEvidence? = nil, confirmedSpeechBinding: DirectorSpeechCaptionBinding? = nil, beats: [Int64] = [], discontinuities: [DirectorRange] = [],
                 quality: [DirectorVisualSample] = []) {
        guard tape.duration == Double(scope.range.duration) / Double(Project.timescale),
              (captions?.count ?? 0) <= CaptionCue.maximumCountPerAsset, beats.count <= 15_000,
              discontinuities.count <= 3600, quality.count <= 3600,
              beats.allSatisfy(scope.range.contains), discontinuities.allSatisfy(scope.range.contains),
              quality.allSatisfy({ scope.range.contains($0.tick) }) else { return nil }
        var spoken: [DirectorRange] = [], partial: [DirectorRange] = []
        for cue in captions ?? [] {
            let (end, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
            guard !overflow, let initial = DirectorRange(start: cue.startTicks, end: end),
                  !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if let clipped = scope.range.intersection(initial) {
                spoken.append(clipped)
                if clipped != initial { partial.append(clipped) }
            }
        }
        // User captions always own the display metadata. Only an exact,
        // trusted same-session application can preserve the raw timing as
        // additional protection; page seams must not split that utterance.
        let bound = confirmedSpeechBinding?.matching(scope: scope, captions: captions)
        let admitted = captions == nil ? rawSpeech : bound
        if let admitted {
            guard admitted.scope == scope else { return nil }
            spoken += admitted.segments.map(\.range)
            partial += admitted.segments.filter(\.truncatedAtCaptureEnd).map(\.range)
        }
        let speech = Self.union(spoken, mergeTouching: false)
        let beats = Array(Set(beats)).sorted()
        let cuts = Self.union(discontinuities)
        var byTick: [Int64: DirectorVisualSample] = [:]
        for q in quality {
            if let prior = byTick[q.tick] {
                // Duplicate timestamps are a single observation, not extra
                // temporal support. Conservatively retain worse measurements.
                byTick[q.tick] = DirectorVisualSample(tick: q.tick,
                    clippedLumaFraction: max(prior.clippedLumaFraction, q.clippedLumaFraction),
                    lumaSpread: min(prior.lumaSpread, q.lumaSpread))
            } else { byTick[q.tick] = q }
        }
        let quality = byTick.values.sorted { $0.tick < $1.tick }
        let binTicks: Int64 = 300
        let total = Int((scope.range.duration + binTicks - 1) / binTicks)
        var known = Dictionary(uniqueKeysWithValues: DirectorChannel.allCases.map { ($0, Set<Int>()) })
        func mark(_ channel: DirectorChannel, _ tick: Int64) {
            guard scope.range.contains(tick) else { return }
            known[channel]?.insert(Int((tick - scope.range.start) / binTicks))
        }
        for sample in tape.samples {
            guard let tick = scope.tick(sample.time) else { continue }
            if sample.audioRMS != nil { mark(.audioEnergy, tick) }
            if sample.sceneActivity != nil { mark(.motion, tick) }
            if sample.textEvidence != nil { mark(.gameText, tick) }
        }
        for beat in beats { mark(.beat, beat) }
        for q in quality { mark(.visualQuality, q.tick) }
        for cue in speech {
            let a = Int((cue.start - scope.range.start) / binTicks)
            let b = Int((cue.end - 1 - scope.range.start) / binTicks)
            for i in a...b { known[.speech]?.insert(i) }
        }
        self.scope = scope
        self.tape = tape
        self.speech = speech
        self.clippedSpeech = Self.union(partial, mergeTouching: false)
        self.speechOrigin = captions != nil ? .storedCaptions : admitted != nil ? .finalLocalSegments : .unknown
        self.rawSpeech = admitted
        self.confirmedSpeechBinding = bound == nil ? nil : confirmedSpeechBinding
        self.beats = beats
        self.discontinuities = cuts
        self.quality = quality
        self.coverage = DirectorChannel.allCases.map { channel in
            let observed = known[channel] ?? []
            var gaps: [DirectorRange] = []
            var start: Int?
            for i in 0...total {
                if i < total && !observed.contains(i) {
                    if start == nil { start = i }
                } else if let first = start {
                    // Compute relative values before addition to avoid overflow
                    // near Int64.max when rounding the final bin upwards.
                    let lo = scope.range.start + Int64(first) * binTicks
                    let hi = scope.range.start + min(scope.range.duration, Int64(i) * binTicks)
                    if let gap = DirectorRange(start: lo, end: hi) { gaps.append(gap) }
                    start = nil
                }
            }
            return DirectorCoverage(channel: channel, observedBins: observed.count, totalBins: total, unknown: gaps)
        }
    }

    static func union(_ ranges: [DirectorRange], mergeTouching: Bool = true) -> [DirectorRange] {
        var merged: [DirectorRange] = []
        for r in ranges.sorted(by: { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }) {
            if let last = merged.last, r.start < last.end || (mergeTouching && r.start == last.end),
               let next = DirectorRange(start: last.start, end: max(last.end, r.end)) {
                merged[merged.count - 1] = next
            } else { merged.append(r) }
        }
        return merged
    }
}
