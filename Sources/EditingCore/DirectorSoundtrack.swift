// SPDX-License-Identifier: MIT
import Foundation

/// Identity of one explicit local audio selection. Placement is intentionally
/// not evidence identity; moving a clip must not require decoding it again.
public struct DirectorSoundtrackScope: Equatable, Hashable, Sendable {
    public static let maximumDurationTicks: Int64 = 180_000 // 300 s at 600 Hz
    public let assetID: UUID
    public let clipID: UUID
    public let range: DirectorRange

    public init?(asset: MediaAsset, clip: Clip) {
        let (end, overflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard asset.kind == .audio, asset.id == clip.assetID, clip.track >= 0,
              !clip.reversed, clip.playbackSpeed == nil, clip.velocityPlan == nil,
              !overflow, end <= asset.durationTicks,
              let range = DirectorRange(start: clip.sourceStartTicks, end: end),
              range.duration <= Self.maximumDurationTicks, clip.timeMap != nil else { return nil }
        self.assetID = asset.id
        self.clipID = clip.id
        self.range = range
    }
}

/// One real observed onset in absolute source time. Strength is the existing
/// detector's local prominence, not probability, semantic phrase or downbeat.
public struct DirectorSoundtrackMarker: Equatable, Hashable, Sendable {
    public let sourceTick: Int64
    public let strength: Double
}

public enum DirectorSoundtrackStatus: String, Equatable, Sendable {
    case unavailableMeasurements, noSupportedRhythm, observedTempoUncertain, observedCadence
}

public struct DirectorSoundtrackEvidence: Equatable, Sendable {
    public let scope: DirectorSoundtrackScope
    public let markers: [DirectorSoundtrackMarker]
    public let estimatedSourceBPM: Double?
    public let observedBins: Int
    public let expectedBins: Int
    public let unknown: [DirectorRange]
    public var status: DirectorSoundtrackStatus {
        if observedBins == 0 { return .unavailableMeasurements }
        if markers.isEmpty { return .noSupportedRhythm }
        return estimatedSourceBPM == nil ? .observedTempoUncertain : .observedCadence
    }

    /// Admit only actual complete 20 ms RMS bins (partial last bin allowed).
    /// A missing bin is unknown, not silence. BeatAnalyzer is the sole detector;
    /// tempo is advisory, never used to generate or fill a beat grid.
    public init?(scope: DirectorSoundtrackScope, samples: [HighlightSample]) {
        let scale = Double(Project.timescale)
        let binTicks: Int64 = 12
        guard Project.timescale == 600, samples.count <= 15_000 else { return nil }
        let duration = scope.range.duration
        let expected = Int((duration + binTicks - 1) / binTicks)
        let seconds = Double(duration) / scale
        guard samples.count <= expected else { return nil }
        var known = [Bool](repeating: false, count: expected)
        var actualTimes = Set<Double>()
        var previous: Double?
        for sample in samples {
            guard sample.time.isFinite, sample.time >= 0, sample.time < seconds,
                  previous.map({ sample.time > $0 }) ?? true,
                  sample.sceneActivity == nil, sample.textEvidence == nil,
                  let rms = sample.audioRMS, rms.isFinite, (0...1).contains(rms) else { return nil }
            let position = sample.time * scale
            let index = Int(position / Double(binTicks))
            guard known.indices.contains(index), !known[index] else { return nil }
            let left = Int64(index) * binTicks
            let right = min(duration, left + binTicks)
            let center = Double(left + right) / 2.0
            guard abs(position - center) <= 0.001 else { return nil }
            previous = sample.time
            known[index] = true
            actualTimes.insert(sample.time)
        }
        let raw = BeatAnalyzer.analyze(samples: samples, duration: seconds)
        if let bpm = raw.estimatedBPM, !bpm.isFinite || bpm <= 0 { return nil }
        var markers: [DirectorSoundtrackMarker] = []
        markers.reserveCapacity(raw.markers.count)
        for marker in raw.markers {
            // Marker identity must trace to one actually admitted observation.
            guard actualTimes.contains(marker.time), marker.strength.isFinite,
                  (0...1).contains(marker.strength),
                  let offset = Int64(exactly: (marker.time * scale).rounded()),
                  offset >= 0, offset <= duration else { return nil }
            if offset == duration { continue } // half-open trim endpoint
            let tick = scope.range.start + offset
            guard markers.last.map({ $0.sourceTick < tick }) ?? true else { return nil }
            markers.append(.init(sourceTick: tick, strength: marker.strength))
        }
        var unknown: [DirectorRange] = []
        var index = 0
        while index < known.count {
            if known[index] { index += 1; continue }
            let start = index
            while index < known.count, !known[index] { index += 1 }
            let a = scope.range.start + Int64(start) * binTicks
            let b = scope.range.start + min(duration, Int64(index) * binTicks)
            if let range = DirectorRange(start: a, end: b) { unknown.append(range) }
        }
        self.scope = scope
        self.markers = markers
        self.estimatedSourceBPM = markers.isEmpty ? nil : raw.estimatedBPM
        self.observedBins = samples.count
        self.expectedBins = expected
        self.unknown = unknown
    }

    /// Proposed soundtrack placement is explicit and independent of the clip's
    /// original location. Reuse Clip.timeMap rather than projecting manually.
    /// No implicit looping, stretching, offset normalization or source trimming.
    public func project(asset: MediaAsset, clip: Clip, draftPlacementTicks: Int64,
                        appendOriginTicks: Int64 = 0) -> DirectorSoundtrackProjection? {
        guard DirectorSoundtrackScope(asset: asset, clip: clip) == scope,
              draftPlacementTicks >= 0, appendOriginTicks >= 0 else { return nil }
        var placed = clip
        placed.timelineStartTicks = draftPlacementTicks
        guard let map = placed.timeMap else { return nil }
        let (projectEnd, overflow) = map.timelineEnd.addingReportingOverflow(appendOriginTicks)
        guard !overflow, projectEnd > appendOriginTicks else { return nil }
        var projection: [DirectorProjectedBeat] = []
        projection.reserveCapacity(markers.count)
        for marker in markers {
            guard let draftTick = map.timelineBoundary(atSourceTick: marker.sourceTick),
                  draftTick >= map.timelineStart, draftTick < map.timelineEnd else { return nil }
            let (projectTick, overflow) = draftTick.addingReportingOverflow(appendOriginTicks)
            guard !overflow else { return nil }
            projection.append(.init(source: marker, draftTick: draftTick, projectTick: projectTick))
        }
        return DirectorSoundtrackProjection(sourceScope: scope, proposedClip: placed,
            appendOriginTicks: appendOriginTicks, draftStartTicks: map.timelineStart,
            draftEndTicks: map.timelineEnd, estimatedSourceBPM: estimatedSourceBPM,
            status: status, beats: projection)
    }
}

public struct DirectorProjectedBeat: Equatable, Hashable, Sendable {
    public let source: DirectorSoundtrackMarker
    public let draftTick: Int64
    public let projectTick: Int64
}

/// The exact proposed audio clip and marker identity for later Apply. These
/// are raw source-track observations, not a claim about audibility after mix.
public struct DirectorSoundtrackProjection: Equatable, Sendable {
    public let sourceScope: DirectorSoundtrackScope
    public let proposedClip: Clip
    public let appendOriginTicks: Int64
    public let draftStartTicks: Int64
    public let draftEndTicks: Int64
    public let estimatedSourceBPM: Double?
    public let status: DirectorSoundtrackStatus
    public let beats: [DirectorProjectedBeat]
}
