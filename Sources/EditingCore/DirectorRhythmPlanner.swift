// SPDX-License-Identifier: MIT
import Foundation

public enum DirectorPacing: String, CaseIterable, Equatable, Sendable {
    case chill, balanced, energetic

    public var preferredShotTicks: Int64 {
        switch self {
        case .chill: return 2400
        case .balanced: return 1800
        case .energetic: return 1200
        }
    }
}

/// One internal edit boundary. Unmatched edits remain explicit; an observed
/// marker is raw soundtrack-source evidence, not proof of audible final mix.
public struct DirectorRhythmCut: Equatable, Sendable {
    public let draftTick: Int64
    public let marker: DirectorProjectedBeat?
    public var signedErrorTicks: Int64? { marker.map { draftTick - $0.draftTick } }
}

public struct DirectorRhythmMetrics: Equatable, Sendable {
    public let internalCuts: Int
    public let matchedCuts: Int
    public let meanAbsoluteErrorTicks: Double?
    public let worstAbsoluteErrorTicks: Int64?
}

public struct DirectorRhythmShot: Equatable, Sendable {
    public let original: DirectorShot
    public let range: DirectorRange
    public let draftStartTicks: Int64
    public var draftEndTicks: Int64 { draftStartTicks + range.duration }
}

public enum DirectorRhythmStatus: String, Equatable, Sendable {
    case noUsableMarkers, unchanged, refined, durationTradeoff
}

public struct DirectorRhythmProposal: Equatable, Sendable {
    public let baseline: DirectorDraft
    public let soundtrack: DirectorSoundtrackProjection
    public let pacing: DirectorPacing
    public let status: DirectorRhythmStatus
    public let effectiveToleranceTicks: Int64
    public let shots: [DirectorRhythmShot]
    public let cuts: [DirectorRhythmCut]
    public let baselineCuts: [DirectorRhythmCut]
    public var baselineMetrics: DirectorRhythmMetrics { Self.metrics(baselineCuts) }
    public var metrics: DirectorRhythmMetrics { Self.metrics(cuts) }
    public var durationTicks: Int64 { shots.last?.draftEndTicks ?? 0 }
    public var shortfallTicks: Int64 { baseline.budget.ticks - durationTicks }
    public var soundtrackOverhangTicks: Int64 { max(0, soundtrack.draftEndTicks - durationTicks) }
    public var soundtrackCoversEntireDraft: Bool { soundtrack.draftStartTicks == 0 && soundtrack.draftEndTicks >= durationTicks }

    /// When exact/greater duration sacrifices alignment, expose the unchanged
    /// shorter option for review instead of claiming a rhythm improvement.
    /// A longer soundtrack may still overhang that option; montage admission
    /// must refuse it rather than silently trimming audio.
    public func shorterBaselineAlternative() -> DirectorRhythmProposal? {
        guard status == .durationTradeoff else { return nil }
        var cursor: Int64 = 0
        let original = baseline.shots.map { shot in
            let placed = DirectorRhythmShot(original: shot, range: shot.range, draftStartTicks: cursor)
            cursor += shot.range.duration
            return placed
        }
        return .init(baseline: baseline, soundtrack: soundtrack, pacing: pacing, status: .unchanged,
                     effectiveToleranceTicks: effectiveToleranceTicks, shots: original,
                     cuts: baselineCuts, baselineCuts: baselineCuts)
    }

    fileprivate static func metrics(_ cuts: [DirectorRhythmCut]) -> DirectorRhythmMetrics {
        let errors = cuts.compactMap { cut in cut.signedErrorTicks.map { abs($0) } }
        let mean = errors.isEmpty ? nil : Double(errors.reduce(Int64.zero, +)) / Double(errors.count)
        return .init(internalCuts: cuts.count, matchedCuts: errors.count,
                     meanAbsoluteErrorTicks: mean, worstAbsoluteErrorTicks: errors.max())
    }
}

/// Bounded refinement of a reviewed v1 selection, not a second media scan or
/// automatic speed changer. All slots remain in chronological source order;
/// exact timing uses cumulative output ticks and real projected markers.
public enum DirectorRhythmPlanner {
    static let maximumChoices = 64
    static let maximumVariants = 8
    static let maximumAdjustment: Int64 = 300
    static let requestedTolerance: Int64 = 120

    struct Variant: Equatable, Sendable {
        let range: DirectorRange
        let visualUtility: Int64
        let displacement: Int64
    }
    struct Slot: Sendable {
        let original: DirectorShot
        let variants: [Variant] // original must be index zero for stable fallback
    }
    struct Solution: Equatable, Sendable {
        let choices: [Int]
        let duration: Int64
        let tolerance: Int64
    }
    private struct Metric {
        var matches: Int = 0
        var error: Int64 = 0
        var visual: Int64 = 0
        var pacing: Int64 = 0
        var displacement: Int64 = 0
        func better(than other: Metric) -> Bool {
            if matches != other.matches { return matches > other.matches }
            if error != other.error { return error < other.error }
            if visual != other.visual { return visual > other.visual }
            if pacing != other.pacing { return pacing < other.pacing }
            return displacement < other.displacement
        }
    }

    /// Check all possible mutually exclusive variants in the same slot order;
    /// the first objective is maximum feasible fill within the budget. At equal
    /// fill, compare actual matched cuts, error, retained visual evidence,
    /// pacing deviation, source displacement, and stable canonical traversal.
    /// Disjoint slot envelopes prove no source duplication between variants.
    /// A reduced explicit tolerance for unusually short pins guarantees all
    /// cut matching windows are disjoint, hence nearest-marker matches are
    /// one-to-one without a second combinatorial matching state.
    static func solve(slots: [Slot], budget: Int64, beats: [DirectorProjectedBeat],
                      pacing: DirectorPacing) throws -> Solution? {
        try Task.checkCancellation()
        guard !slots.isEmpty, slots.count <= maximumChoices, budget > 0,
              budget <= DirectorBudget.seconds60.ticks, beats.count <= 15_000 else { return nil }
        var minimum = Int64.max
        var previousEnd: Int64?
        for slot in slots {
            guard !slot.variants.isEmpty, slot.variants.count <= maximumVariants,
                  slot.variants[0].range == slot.original.range,
                  slot.variants.allSatisfy({ $0.range.duration <= budget && $0.visualUtility >= 0 &&
                    $0.visualUtility <= 36_000_000 && $0.displacement >= 0 && $0.displacement <= 600 }) else { return nil }
            guard let left = slot.variants.map({ $0.range.start }).min(),
                  let right = slot.variants.map({ $0.range.end }).max(),
                  let shortest = slot.variants.map({ $0.range.duration }).min(),
                  previousEnd.map({ $0 <= left }) ?? true else { return nil }
            previousEnd = right
            minimum = min(minimum, shortest)
        }
        let tolerance = min(requestedTolerance, (minimum - 1) / 2)
        let cap = Int(budget)
        let markers = beats.filter { $0.draftTick > 0 && $0.draftTick < budget }
        guard zip(markers, markers.dropFirst()).allSatisfy({ $0.0.draftTick < $0.1.draftTick }) else { return nil }
        var markerAt = [Int32](repeating: -1, count: cap + 1)
        var next = 0
        for tick in 1..<cap {
            while next < markers.count && markers[next].draftTick < Int64(tick) { next += 1 }
            var best = -1
            var distance = tolerance + 1
            if next > 0 {
                let delta = Int64(tick) - markers[next - 1].draftTick
                if delta <= tolerance { best = next - 1; distance = delta }
            }
            if next < markers.count {
                let delta = markers[next].draftTick - Int64(tick)
                if delta <= tolerance && delta < distance { best = next }
            }
            if best >= 0 { markerAt[tick] = Int32(best) }
        }
        let stride = cap + 1
        var back = [UInt8](repeating: UInt8.max, count: slots.count * stride)
        var current = [Metric?](repeating: nil, count: stride)
        current[0] = Metric()
        for (index, slot) in slots.enumerated() {
            try Task.checkCancellation()
            var following = [Metric?](repeating: nil, count: stride)
            for tick in 0...cap {
                guard let prior = current[tick] else { continue }
                for (choice, variant) in slot.variants.enumerated() {
                    let end = tick + Int(variant.range.duration)
                    guard end <= cap else { continue }
                    var score = prior
                    if index + 1 < slots.count, markerAt[end] >= 0 {
                        let marker = markers[Int(markerAt[end])]
                        score.matches += 1
                        score.error += abs(Int64(end) - marker.draftTick)
                    }
                    score.visual += variant.visualUtility
                    let deviation = abs(variant.range.duration - pacing.preferredShotTicks)
                    // Absolute target deviation can distinguish pacing styles
                    // at fixed slot count and total. Squared deviation cannot:
                    // its target-dependent terms cancel at equal total fill.
                    score.pacing += deviation
                    score.displacement += variant.displacement
                    if let existing = following[end], !score.better(than: existing) { continue }
                    following[end] = score
                    back[index * stride + end] = UInt8(choice)
                }
            }
            current = following
        }
        try Task.checkCancellation()
        guard let best = current.lastIndex(where: { $0 != nil }), best > 0 else { return nil }
        var end = best
        var selected = [Int](repeating: 0, count: slots.count)
        for index in slots.indices.reversed() {
            let choice = Int(back[index * stride + end])
            guard slots[index].variants.indices.contains(choice) else { return nil }
            selected[index] = choice
            end -= Int(slots[index].variants[choice].range.duration)
        }
        guard end == 0 else { return nil }
        return Solution(choices: selected, duration: Int64(best), tolerance: tolerance)
    }

    /// Rebuild a manually reviewed, ordered set of cinematic source windows
    /// using actual measured visual quality, not arbitrary invented scores.
    /// A user review can supply a larger scene than the v1 nominal partition;
    /// pinning is separate so the rhythm pass can still propose safe variants.
    public static func reviewedCinematicBaseline(evidence: DirectorEvidence,
                                                 ranges: [DirectorRange], budget: DirectorBudget,
                                                 selection: DirectorSelection = .init()) throws -> DirectorDraft {
        try Task.checkCancellation()
        guard !ranges.isEmpty, ranges.count <= maximumChoices,
              ranges.allSatisfy({ evidence.scope.range.contains($0) && $0.duration >= 300 && $0.duration <= budget.ticks }),
              zip(ranges, ranges.dropFirst()).allSatisfy({ $0.0.end <= $0.1.start }),
              ranges.reduce(Int64.zero, { $0 + $1.duration }) <= budget.ticks,
              selection.pinned.count <= maximumChoices, selection.excluded.count <= 256,
              selection.excluded.allSatisfy(evidence.scope.range.contains),
              selection.pinned.allSatisfy(ranges.contains),
              ranges.allSatisfy({ r in !selection.excluded.contains(where: r.overlaps) }) else {
            throw DirectorError.invalidSelection
        }
        let protection = evidence.speech + evidence.discontinuities
        var shots: [DirectorShot] = []
        for range in ranges {
            guard protection.allSatisfy({ p in
                !(p.start < range.start && range.start < p.end) && !(p.start < range.end && range.end < p.end)
            }) else { throw DirectorError.invalidSelection }
            let quality = evidence.quality.filter { range.contains($0.tick) }
            let observedBins = Set(quality.map { ($0.tick-evidence.scope.range.start)/300 })
            guard observedBins.count >= 2 else { throw DirectorError.invalidSelection }
            let brightness = 1 - quality.reduce(0.0) { $0 + $1.clippedLumaFraction } / Double(quality.count)
            let spread = quality.reduce(0.0) { $0 + $1.lumaSpread } / Double(quality.count)
            guard brightness > 0.12, spread > 0.08 else { throw DirectorError.invalidSelection }
            let score = 0.35 * brightness * min(1, spread / 0.3)
            var reasons: [DirectorReason] = [.visualQuality]
            if selection.pinned.contains(range) { reasons.append(.userPinned) }
            shots.append(.init(range: range, representativeTick: range.start + range.duration / 2,
                               score: score, reasons: reasons))
        }
        return DirectorDraft(scope: evidence.scope, mode: .cinematicMusic, budget: budget,
                             selection: selection, alternatives: shots, shots: shots,
                             evidenceSnapshot: evidence)
    }

    /// New draft generation applies a pacing preset to the existing visual
    /// selection before refining it against the separate soundtrack. The
    /// non-beat baseline uses the same preset; all modes reuse one evidence set.
    public static func plan(evidence: DirectorEvidence, mode: DirectorMode, budget: DirectorBudget,
                            selection: DirectorSelection = .init(), soundtrack: DirectorSoundtrackProjection,
                            pacing: DirectorPacing = .balanced) throws -> DirectorRhythmProposal {
        let baseline = try EditingDirector.plan(evidence: evidence, mode: mode, budget: budget,
                                                 selection: selection, pacing: pacing)
        return try refine(baseline: baseline, evidence: evidence, soundtrack: soundtrack, pacing: pacing)
    }

    /// Every chosen source window remains in its disjoint envelope. We keep
    /// all explicit pins and genuine gaming-event windows exactly. Other shots
    /// may move only one edge by up to 0.5 s, retaining the representative
    /// observation and respecting protected captions, cuts, exclusions and
    /// measured coverage where extending. No automatic gap-filling.
    public static func refine(baseline: DirectorDraft, evidence: DirectorEvidence,
                              soundtrack: DirectorSoundtrackProjection,
                              pacing: DirectorPacing = .balanced) throws -> DirectorRhythmProposal {
        try Task.checkCancellation()
        // Original shot scores and reasons belong to exactly the observations
        // that produced the baseline. Do not mix them with a later scan.
        guard baseline.evidenceSnapshot == evidence else { throw DirectorError.staleSource }
        let protection = evidence.speech + evidence.discontinuities
        guard baseline.scope == evidence.scope, baseline.scope.assetID != soundtrack.sourceScope.assetID,
              baseline.shots.count <= maximumChoices, baseline.selection.pinned.count <= maximumChoices,
              baseline.selection.excluded.count <= 256,
              baseline.selection.excluded.allSatisfy(baseline.scope.range.contains),
              baseline.shots.allSatisfy({ shot in
                  baseline.scope.range.contains(shot.range) && shot.range.duration <= baseline.budget.ticks &&
                  shot.range.contains(shot.representativeTick) && shot.score.isFinite && (0...1).contains(shot.score)
              }),
              baseline.selection.pinned.allSatisfy({ pin in baseline.shots.contains { $0.range == pin } }),
              baseline.shots.allSatisfy({ shot in !baseline.selection.excluded.contains(where: shot.range.overlaps) }),
              zip(baseline.shots, baseline.shots.dropFirst()).allSatisfy({ $0.0.range.end <= $0.1.range.start }),
              baseline.shots.reduce(Int64.zero, { $0 + $1.range.duration }) <= baseline.budget.ticks,
              baseline.shots.allSatisfy({ shot in
                  protection.allSatisfy { p in
                      !(p.start < shot.range.start && shot.range.start < p.end) &&
                      !(p.start < shot.range.end && shot.range.end < p.end)
                  }
              }) else { throw DirectorError.invalidSelection }
        let slots = makeSlots(baseline, evidence: evidence, soundtrack: soundtrack)
        let minimum = slots.flatMap(\.variants).map { $0.range.duration }.min() ?? 1
        let tolerance = min(requestedTolerance, (minimum - 1) / 2)
        let baselineShots = placed(slots.map { ($0.original, $0.original.range) })
        let baselineCuts = cuts(baselineShots, beats: soundtrack.beats, tolerance: tolerance)
        let usable = soundtrack.beats.contains { $0.draftTick > 0 && $0.draftTick < baseline.budget.ticks }
        guard slots.count > 1, usable,
              let result = try solve(slots: slots, budget: baseline.budget.ticks,
                                     beats: soundtrack.beats, pacing: pacing) else {
            return .init(baseline: baseline, soundtrack: soundtrack, pacing: pacing,
                         status: usable ? .unchanged : .noUsableMarkers, effectiveToleranceTicks: tolerance,
                         shots: baselineShots, cuts: baselineCuts, baselineCuts: baselineCuts)
        }
        let refined = placed(zip(slots, result.choices).map { slot, index in
            (slot.original, slot.variants[index].range)
        })
        let matched = cuts(refined, beats: soundtrack.beats, tolerance: result.tolerance)
        // If no proposed edit can actually match an onset, retain the review
        // rather than relabel an unrelated pacing/fill change as Beat Sync.
        guard matched.contains(where: { $0.marker != nil }) else {
            return .init(baseline: baseline, soundtrack: soundtrack, pacing: pacing,
                         status: .unchanged, effectiveToleranceTicks: result.tolerance,
                         shots: baselineShots, cuts: baselineCuts, baselineCuts: baselineCuts)
        }
        let changed = refined != baselineShots
        let before = DirectorRhythmProposal.metrics(baselineCuts)
        let after = DirectorRhythmProposal.metrics(matched)
        // Counts precede error: a lower mean over fewer matched cuts is not
        // a rhythm improvement. Compare timing error only at equal coverage.
        let poorerAlignment = after.matchedCuts < before.matchedCuts ||
            (after.matchedCuts == before.matchedCuts &&
             (after.meanAbsoluteErrorTicks ?? 0) > (before.meanAbsoluteErrorTicks ?? 0))
        let durationTradeoff = result.duration > baseline.durationTicks && poorerAlignment
        return .init(baseline: baseline, soundtrack: soundtrack, pacing: pacing,
                     status: durationTradeoff ? .durationTradeoff : changed ? .refined : .unchanged,
                     effectiveToleranceTicks: result.tolerance,
                     shots: refined, cuts: matched, baselineCuts: baselineCuts)
    }

    private static func placed(_ ranges: [(DirectorShot, DirectorRange)]) -> [DirectorRhythmShot] {
        var offset: Int64 = 0
        return ranges.map { original, range in
            let shot = DirectorRhythmShot(original: original, range: range, draftStartTicks: offset)
            offset += range.duration
            return shot
        }
    }

    private static func cuts(_ shots: [DirectorRhythmShot], beats: [DirectorProjectedBeat],
                             tolerance: Int64) -> [DirectorRhythmCut] {
        guard let end = shots.last?.draftEndTicks else { return [] }
        return shots.dropLast().map { shot in
            let tick = shot.draftEndTicks
            let marker = beats.filter { beat in
                beat.draftTick > 0 && beat.draftTick < end && abs(beat.draftTick - tick) <= tolerance
            }.min { a, b in
                let x = abs(a.draftTick - tick), y = abs(b.draftTick - tick)
                return x == y ? a.draftTick < b.draftTick : x < y
            }
            return DirectorRhythmCut(draftTick: tick, marker: marker)
        }
    }

    static func makeSlots(_ draft: DirectorDraft, evidence: DirectorEvidence,
                                  soundtrack: DirectorSoundtrackProjection) -> [Slot] {
        let protection = evidence.speech + evidence.discontinuities
        let channel: DirectorChannel = draft.mode == .talkingVideo ? .speech :
            (draft.mode == .cinematicMusic ? .visualQuality : .motion)
        let unknown = evidence.coverage.first(where: { $0.channel == channel })?.unknown ?? [evidence.scope.range]
        let motionPeaks: [Int64] = draft.shots.contains(where: { $0.reasons.contains(.sustainedMotion) })
            ? MotionRanker.suggestions(from: evidence.tape.samples, duration: evidence.tape.duration).compactMap { evidence.scope.tick($0.peakTime) }
            : []
        var result: [Slot] = []
        var output: Int64 = 0
        for (i, shot) in draft.shots.enumerated() {
            let r = shot.range
            let start = output
            output += r.duration
            let baseUtility = Int64((max(0, min(1, shot.score)) * 1000).rounded())
            let base = Variant(range: r, visualUtility: baseUtility * r.duration, displacement: 0)
            var variants = [base]
            let fixed = draft.selection.pinned.contains(r) || shot.reasons.contains(.userPinned) ||
                shot.reasons.contains(.corroboratedActivity) || shot.reasons.contains(.observedEventText) ||
                shot.reasons.contains(.eventAnchor)
            guard !fixed else { result.append(.init(original: shot, variants: variants)); continue }
            let left: Int64
            if i == 0 { left = evidence.scope.range.start }
            else { let previous = draft.shots[i-1].range.end; left = previous + (r.start - previous)/2 }
            let right: Int64
            if i + 1 == draft.shots.count { right = evidence.scope.range.end }
            else { let next = draft.shots[i+1].range.start; right = r.end + (next - r.end)/2 }
            func delta(_ tick: Int64) -> Int64? {
                let nearby = soundtrack.beats.filter { $0.draftTick > 0 && abs($0.draftTick - tick) <= maximumAdjustment }
                return nearby.min(by: { a,b in
                    let x = abs(a.draftTick-tick), y = abs(b.draftTick-tick)
                    return x == y ? a.draftTick < b.draftTick : x < y
                }).map { $0.draftTick - tick }
            }
            var edits: [(Int64,Int64)] = []
            if i + 1 < draft.shots.count, let d = delta(output), d != 0 { edits.append((0,d)) }
            if i > 0, let d = delta(start), d != 0 { edits.append((d,0)) }
            edits += [(0,-120),(0,120),(-120,0),(120,0),(0,-300),(0,300),(-300,0),(300,0)]
            for (ds,de) in edits where variants.count < maximumVariants {
                let (a, ao) = r.start.addingReportingOverflow(ds)
                let (b, bo) = r.end.addingReportingOverflow(de)
                guard !ao, !bo, a >= left, b <= right,
                      let candidate = DirectorRange(start: a, end: b), candidate.duration >= 300,
                      candidate.duration <= draft.budget.ticks, candidate.contains(shot.representativeTick),
                      !draft.selection.excluded.contains(where: candidate.overlaps),
                      !variants.contains(where: { $0.range == candidate }) else { continue }
                // A new boundary must not split observed speech/cut brackets;
                // an existing protected intersection may never be removed.
                guard protection.allSatisfy({ p in
                    !(p.start < a && a < p.end) && !(p.start < b && b < p.end) &&
                    (r.intersection(p).map(candidate.contains) ?? true)
                }) else { continue }
                if a < r.start, let extensionRange = DirectorRange(start: a, end: r.start),
                   unknown.contains(where: extensionRange.overlaps) { continue }
                if b > r.end, let extensionRange = DirectorRange(start: r.end, end: b),
                   unknown.contains(where: extensionRange.overlaps) { continue }
                // Keep the baseline reason defensible after trimming, not
                // merely its possibly synthetic midpoint representative.
                if shot.reasons.contains(.visualQuality) {
                    let quality = evidence.quality.filter { candidate.contains($0.tick) }
                    let bins = Set(quality.map { ($0.tick-evidence.scope.range.start)/300 })
                    guard bins.count >= 2 else { continue }
                    let brightness = 1 - quality.reduce(0.0) { $0 + $1.clippedLumaFraction } / Double(quality.count)
                    let spread = quality.reduce(0.0) { $0 + $1.lumaSpread } / Double(quality.count)
                    guard brightness > 0.12, spread > 0.08 else { continue }
                }
                if shot.reasons.contains(.sourceBeat) && !evidence.beats.contains(where: candidate.contains) { continue }
                if shot.reasons.contains(.sustainedMotion) && !motionPeaks.contains(where: candidate.contains) { continue }
                guard let shared = r.intersection(candidate) else { continue }
                variants.append(.init(range: candidate, visualUtility: baseUtility * shared.duration,
                                      displacement: abs(ds) + abs(de)))
            }
            result.append(.init(original: shot, variants: variants))
        }
        return result
    }
}
