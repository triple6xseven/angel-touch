// SPDX-License-Identifier: MIT
import Foundation

public enum DirectorMode: String, CaseIterable, Hashable, Sendable {
    case gamingHighlights, talkingVideo, cinematicMusic
}

public enum DirectorBudget: Int, CaseIterable, Hashable, Sendable {
    case seconds15 = 15, seconds30 = 30, seconds60 = 60
    public var ticks: Int64 { Int64(rawValue) * Int64(Project.timescale) }
}

public enum DirectorReason: String, Equatable, Sendable {
    case corroboratedActivity, observedEventText, sustainedMotion, captionedSpeech, observedSpeechSegment
    case sourceBeat, visualQuality, cutCandidateBoundary, clippedCaption, clippedSpeechSegment, userPinned, eventAnchor
}

public struct DirectorShot: Identifiable, Equatable, Sendable {
    public var id: DirectorRange { range }
    public let range: DirectorRange
    public let representativeTick: Int64
    /// Relative utility within this mode, not a probability.
    public let score: Double
    public let reasons: [DirectorReason]
}

public struct DirectorSelection: Equatable, Sendable {
    public var pinned: Set<DirectorRange>
    public var excluded: Set<DirectorRange>

    public init(pinned: Set<DirectorRange> = [], excluded: Set<DirectorRange> = []) {
        self.pinned = pinned
        self.excluded = excluded
    }
}

public struct DirectorDraft: Equatable, Sendable {
    public let scope: DirectorScope
    public let mode: DirectorMode
    public let budget: DirectorBudget
    public let selection: DirectorSelection
    public let alternatives: [DirectorShot]
    public let shots: [DirectorShot]
    /// Immutable, bounded planning evidence. Arrays share storage with the scan
    /// until copied; source scope alone cannot identify a changed observation.
    let evidenceSnapshot: DirectorEvidence
    public var durationTicks: Int64 { shots.reduce(0) { $0 + $1.range.duration } }
    public var shortfallTicks: Int64 { budget.ticks - durationTicks }

    /// A one-transaction, editable project proposal. Retain source attributes,
    /// original media IDs and captions; no export or project mutation. The
    /// integrator must additionally revalidate the native file/source key.
    public func montageProject(asset: MediaAsset, original: Clip, canvasWidth: Int,
                               canvasHeight: Int, matteAsset: MediaAsset? = nil) throws -> Project {
        guard !shots.isEmpty, DirectorScope(asset: asset, clip: original) == scope else {
            throw DirectorError.staleSource
        }
        guard try DirectorMontageAssets.preservesCaptionBoundaries(ranges: shots.map(\.range),
            scope: scope.range, cues: asset.captionCues) else { throw DirectorError.staleSource }
        let companions = try DirectorMontageAssets.matteCompanion(video: asset, original: original, supplied: matteAsset)
        var clips: [Clip] = []
        var cursor: Int64 = 0
        for shot in shots {
            var next = original
            next.id = UUID()
            next.sourceStartTicks = shot.range.start
            next.sourceDurationTicks = shot.range.duration
            next.timelineStartTicks = cursor
            cursor += shot.range.duration
            clips.append(next)
        }
        let project = Project(assets: [asset] + companions, clips: clips, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        try project.validate()
        return project
    }
}

/// The source-scanning scope remains usable on a processed video. A montage,
/// by contrast, must carry the exact companion or refuse rather than lose it.
enum DirectorMontageAssets {
    /// A boundary may touch or truncate at the selected source's edge, but
    /// cannot cut strictly inside a current observed caption interval.
    static func preservesCaptionBoundaries(ranges: [DirectorRange], scope: DirectorRange,
                                           cues: [CaptionCue]?) throws -> Bool {
        let boundaries = ranges.flatMap { [$0.start, $0.end] }.sorted()
        var position = 0
        for cue in cues ?? [] {
            let lower = max(scope.start, cue.startTicks)
            let upper = min(scope.end, try cue.checkedEndTicks())
            guard lower < upper else { continue }
            while position < boundaries.count && boundaries[position] <= lower { position += 1 }
            if position < boundaries.count && boundaries[position] < upper { return false }
        }
        return true
    }

    static func matteCompanion(video: MediaAsset, original: Clip, supplied: MediaAsset?) throws -> [MediaAsset] {
        guard let matte = original.subjectMatte else {
            guard supplied == nil else { throw DirectorError.missingSubjectMatte }
            return []
        }
        let (end, overflow) = original.sourceStartTicks.addingReportingOverflow(original.sourceDurationTicks)
        guard !overflow, let supplied, supplied.id == matte.assetID, supplied.id != video.id,
              supplied.kind == .subjectMatte,
              matte.covers(start: original.sourceStartTicks, end: end,
                           sourceEnd: video.durationTicks, matteDuration: supplied.durationTicks) else {
            throw DirectorError.missingSubjectMatte
        }
        return [supplied]
    }
}

public enum DirectorError: LocalizedError, Equatable, Sendable {
    case invalidSelection, staleSource, incompatibleReplacement, missingSubjectMatte
    public var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Pinned or excluded ranges conflict, exceed the duration, or leave the selected source."
        case .staleSource: return "The selected source or draft is no longer current."
        case .missingSubjectMatte: return "The reviewed subject matte must accompany the source clip."
        case .incompatibleReplacement: return "The replacement would conflict with another shot or the duration."
        }
    }
}

/// Deterministic source-window proposal, not a semantic understanding or
/// soundtrack synchronizer. Beat-aware cuts align to source onsets only.
public enum EditingDirector {
    private static let maximumChoices = 64
    private static let nominal: Int64 = 1800
    private static let minimum: Int64 = 300
    private static let snapRadius: Int64 = 120
    private struct WeightedShot {
        let shot: DirectorShot
        let utility: Double
    }

    /// A shared partition avoids reusing footage. Protect actual caption
    /// intervals and uncertain visual discontinuity brackets. Choose only
    /// measured nearest beats (earlier on ties), never extrapolate a grid.
    private static func segments(_ e: DirectorEvidence, eventContext: [DirectorRange], nominal: Int64) -> [DirectorRange] {
        let scope = e.scope.range
        // A corroborated highlight already has deliberate lead-in and
        // follow-through. A fixed rhythmic boundary must not amputate its
        // context merely to fit a nominal three-second window.
        let protection = DirectorEvidence.union(e.speech + e.discontinuities + eventContext, mergeTouching: false)
        func safe(_ tick: Int64) -> Bool {
            !protection.contains { $0.start < tick && tick < $0.end }
        }
        let mandatory = (e.discontinuities.map(\.end) + eventContext.flatMap { [$0.start, $0.end] })
            .filter { $0 > scope.start && $0 < scope.end && safe($0) }
        var anchors = Array(Set(mandatory + [scope.end])).sorted()
        if anchors.isEmpty { anchors = [scope.end] }
        var out: [DirectorRange] = []
        var start = scope.start
        for stop in anchors where stop > start {
            while stop - start > nominal + minimum {
                var boundary = start + nominal
                if let protected = protection.first(where: { $0.start < boundary && boundary < $0.end }) {
                    boundary = protected.end
                }
                if boundary >= stop || stop - boundary < minimum { break }
                let nearby = e.beats.filter { tick in
                    tick >= start + minimum && tick <= stop - minimum &&
                    abs(tick - boundary) <= snapRadius && safe(tick)
                }.min { a, b in
                    let da = abs(a-boundary), db = abs(b-boundary)
                    return da == db ? a < b : da < db
                }
                if let nearby { boundary = nearby }
                guard let r = DirectorRange(start: start, end: boundary) else { break }
                out.append(r)
                start = boundary
            }
            if let r = DirectorRange(start: start, end: stop) {
                out.append(r); start = stop
            }
        }
        return out
    }

    public static func plan(evidence e: DirectorEvidence, mode: DirectorMode,
                            budget: DirectorBudget, selection: DirectorSelection = .init(),
                            pacing: DirectorPacing? = nil) throws -> DirectorDraft {
        try Task.checkCancellation()
        let pins = selection.pinned.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        let protection = e.speech + e.discontinuities
        func safePin(_ pin: DirectorRange) -> Bool {
            !protection.contains { protected in
                (protected.start < pin.start && pin.start < protected.end) ||
                (protected.start < pin.end && pin.end < protected.end)
            }
        }
        guard pins.count <= maximumChoices, selection.excluded.count <= 256,
              pins.allSatisfy(e.scope.range.contains), pins.allSatisfy(safePin),
              selection.excluded.allSatisfy(e.scope.range.contains),
              zip(pins, pins.dropFirst()).allSatisfy({ !$0.0.overlaps($0.1) }),
              pins.allSatisfy({ pin in !selection.excluded.contains(where: pin.overlaps) }),
              pins.allSatisfy({ $0.duration <= budget.ticks }),
              pins.reduce(Int64.zero, { $0 + $1.duration }) <= budget.ticks else {
            throw DirectorError.invalidSelection
        }
        let samples = e.tape.samples
        let highlights = mode == .gamingHighlights ?
            HighlightRanker.suggestions(from: samples, duration: e.tape.duration, limit: 64) : []
        let events = mode == .gamingHighlights ?
            HighlightRanker.suggestions(from: samples, duration: e.tape.duration, limit: 64,
                                        requiredEvidence: .eventText) : []
        let motions = MotionRanker.suggestions(from: samples, duration: e.tape.duration)
        let observedEventRanges = (highlights + events).compactMap { suggestion -> DirectorRange? in
            guard let start = e.scope.tick(suggestion.start, endpoint: true),
                  let end = e.scope.tick(suggestion.end, endpoint: true) else { return nil }
            return DirectorRange(start: start, end: end)
        }
        // Touching half-open events do not overlap and may be separate
        // editorial choices. Only truly overlapping context is combined.
        let eventContext = DirectorEvidence.union(observedEventRanges, mergeTouching: false)
        let eventAlreadyPinned = observedEventRanges.contains { context in pins.contains { $0.contains(context) } }
        try Task.checkCancellation()
        func peak(_ suggestions: [HighlightSuggestion], in r: DirectorRange) -> HighlightSuggestion? {
            suggestions.filter { item in
                e.scope.tick(item.peakTime).map(r.contains) == true
            }.max { $0.score < $1.score }
        }
        var eligible: [DirectorShot] = []
        for r in segments(e, eventContext: eventContext, nominal: pacing?.preferredShotTicks ?? nominal) {
            try Task.checkCancellation()
            guard r.duration >= minimum, r.duration <= budget.ticks,
                  !pins.contains(where: r.overlaps), !selection.excluded.contains(where: r.overlaps)
            else { continue }
            var score = 0.0, reasons: [DirectorReason] = []
            var representative = r.start + r.duration / 2
            let speech = e.speech.compactMap(r.intersection).reduce(Int64.zero) { $0 + $1.duration }
            let motion = peak(motions, in: r)
            let beats = e.beats.filter(r.contains)
            let quality = e.quality.filter { r.contains($0.tick) }
            switch mode {
            case .gamingHighlights:
                if let event = peak(events, in: r) {
                    score = 0.65 + 0.35 * event.score
                    reasons = [.observedEventText, .corroboratedActivity]
                    representative = e.scope.tick(event.peakTime) ?? representative
                } else if let dual = peak(highlights, in: r) {
                    score = 0.35 + 0.3 * dual.score
                    reasons = [.corroboratedActivity]
                    representative = e.scope.tick(dual.peakTime) ?? representative
                } else if let motion {
                    score = 0.15 + 0.2 * motion.score
                    reasons = [.sustainedMotion]
                    representative = e.scope.tick(motion.peakTime) ?? representative
                }
            case .talkingVideo:
                if speech > 0 {
                    score = 0.3 + 0.7 * Double(speech) / Double(r.duration)
                    let fromRecognizer = e.speechOrigin == .finalLocalSegments
                    reasons = [fromRecognizer ? .observedSpeechSegment : .captionedSpeech]
                    if e.clippedSpeech.contains(where: r.overlaps) {
                        reasons.append(fromRecognizer ? .clippedSpeechSegment : .clippedCaption)
                    }
                    if let first = e.speech.compactMap(r.intersection).first {
                        representative = first.start + first.duration / 2
                    }
                }
            case .cinematicMusic:
                if Set(quality.map { ($0.tick-e.scope.range.start)/300 }).count >= 2 {
                    let light = 1 - quality.reduce(0) { $0 + $1.clippedLumaFraction } / Double(quality.count)
                    let spread = quality.reduce(0) { $0 + $1.lumaSpread } / Double(quality.count)
                    if light > 0.12 && spread > 0.08 {
                        score = 0.35 * light * min(1, spread / 0.3)
                        reasons.append(.visualQuality)
                    }
                }
                if let motion {
                    score += 0.25 * motion.score; reasons.append(.sustainedMotion)
                }
                if !beats.isEmpty && !reasons.isEmpty {
                    score += 0.25; reasons.append(.sourceBeat)
                    representative = beats.min(by: { abs($0 - representative) < abs($1 - representative) }) ?? representative
                }
            }
            guard !reasons.isEmpty, score > 0 else { continue }
            if e.discontinuities.contains(where: { $0.end == r.start || $0.end == r.end }) {
                reasons.append(.cutCandidateBoundary)
            }
            eligible.append(DirectorShot(range: r, representativeTick: representative,
                                         score: min(1, score), reasons: reasons))
        }
        // Rank duration-weighted utility, not many tiny cuts merely because
        // they have more individual scores. Disjoint candidates use the
        // established exact-tick bounded knapsack. Ties prefer earlier range.
        let ranked = eligible.sorted {
            let a = $0.score * Double($0.range.duration), b = $1.score * Double($1.range.duration)
            return a == b ? $0.range.start < $1.range.start : a > b
        }
        // Temporal diversity, not semantic object diversity: discount the
        // repeated rank within each of eight source regions. This soft
        // preference never forbids the only useful scene.
        var regionRanks: [Int: Int] = [:]
        var diversified: [WeightedShot] = []
        diversified.reserveCapacity(ranked.count)
        for shot in ranked {
            let offset = shot.range.start - e.scope.range.start
            let region = min(7, Int(offset * 8 / e.scope.range.duration))
            let rank = regionRanks[region, default: 0]
            regionRanks[region] = rank + 1
            let baseUtility = shot.score * Double(shot.range.duration)
            let discount = 1.0 + Double(rank) * 0.12
            diversified.append(WeightedShot(shot: shot, utility: baseUtility / discount))
        }
        diversified.sort { left, right in
            if left.utility != right.utility { return left.utility > right.utility }
            return left.shot.range.start < right.shot.range.start
        }
        let remaining = budget.ticks - pins.reduce(Int64.zero, { $0 + $1.duration })
        // Capacity eligibility precedes the shortlist; a high-rated long
        // shot cannot hide a shorter candidate that fits after manual pins.
        let fitting = diversified.filter { item in item.shot.range.duration <= remaining }
        let capacity = maximumChoices - pins.count
        // Gaming must not lose the best corroborated event merely because
        // unrelated ordinary motion fills the target duration exactly.
        // Manual pins/exclusions and source bounds already won above;
        // anchor only a genuinely eligible event that fits the remainder.
        var anchor: WeightedShot?
        if mode == .gamingHighlights && capacity > 0 && !eventAlreadyPinned {
            for item in fitting {
                let shot = item.shot
                guard shot.reasons.contains(.corroboratedActivity) ||
                      shot.reasons.contains(.observedEventText) else { continue }
                if let prior = anchor {
                    let event = shot.reasons.contains(.observedEventText)
                    let priorEvent = prior.shot.reasons.contains(.observedEventText)
                    if event != priorEvent {
                        if !event { continue }
                    } else if shot.score < prior.shot.score ||
                              (shot.score == prior.shot.score && shot.range.start >= prior.shot.range.start) {
                        continue
                    }
                }
                anchor = item
            }
        }
        var choices: [WeightedShot] = []
        if let anchor {
            let priority = DirectorShot(range: anchor.shot.range, representativeTick: anchor.shot.representativeTick,
                                        score: anchor.shot.score, reasons: anchor.shot.reasons + [.eventAnchor])
            choices.append(WeightedShot(shot: priority, utility: anchor.utility))
        }
        let anchorRange: DirectorRange? = anchor?.shot.range
        let freeAfterAnchor = remaining - (anchorRange?.duration ?? 0)
        for item in fitting where choices.count < capacity {
            if item.shot.range != anchorRange && item.shot.range.duration <= freeAfterAnchor {
                choices.append(item)
            }
        }
        let shortlist: [DirectorShot] = choices.map { item in item.shot }
        var alternativePool: [DirectorShot] = shortlist
        var seen = Set<DirectorRange>(shortlist.map { shot in shot.range })
        for item in diversified where alternativePool.count < maximumChoices - pins.count {
            if seen.insert(item.shot.range).inserted { alternativePool.append(item.shot) }
        }
        let fixed = pins.map {
            DirectorShot(range: $0, representativeTick: $0.start + $0.duration / 2,
                         score: 0, reasons: [.userPinned])
        }
        let durations: [Int64] = shortlist.map { shot in shot.range.duration }
        let scores: [Double] = choices.map { item in item.utility / Double(budget.ticks) }
        let selected: [Int] = remaining > 0
            ? selectBudget(durations: durations, scores: scores, budgetTicks: remaining,
                           requiredIndex: anchor == nil ? nil : 0) : []
        try Task.checkCancellation()
        let shots = (fixed + selected.map { shortlist[$0] }).sorted { $0.range.start < $1.range.start }
        return DirectorDraft(scope: e.scope, mode: mode, budget: budget, selection: selection,
                             alternatives: (fixed + alternativePool).sorted { $0.range.start < $1.range.start }, shots: shots,
                             evidenceSnapshot: e)
    }

    /// Reuse the exact existing bounded optimizer twice. Duration-only
    /// integer utility finds the maximum feasible fill; if the quality
    /// optimum has equal fill, prefer it. Otherwise choose the rank-ordered
    /// max-fill result, never stretching, duplicating or inventing footage.
    static func selectBudget(durations: [Int64], scores: [Double], budgetTicks: Int64,
                             requiredIndex: Int? = nil) -> [Int] {
        guard durations.count == scores.count, durations.count <= maximumChoices,
              budgetTicks > 0, budgetTicks <= DirectorBudget.seconds60.ticks,
              durations.allSatisfy({ $0 > 0 }),
              scores.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else { return [] }
        if let index = requiredIndex {
            guard durations.count == scores.count, durations.indices.contains(index),
                  durations[index] > 0, durations[index] <= budgetTicks else { return [] }
            let rest = durations.indices.filter { $0 != index }
            let free = budgetTicks - durations[index]
            let extra = free > 0 ? selectBudget(durations: rest.map { durations[$0] },
                                               scores: rest.map { scores[$0] }, budgetTicks: free) : []
            return ([index] + extra.map { rest[$0] }).sorted()
        }
        let quality = HighlightDraftPlanner.select(durations: durations, scores: scores, budgetTicks: budgetTicks)
        let filled = HighlightDraftPlanner.select(durations: durations,
            scores: durations.map { Double($0) / 1_000_000 }, budgetTicks: budgetTicks)
        let q = quality.reduce(Int64.zero) { $0 + durations[$1] }
        let f = filled.reduce(Int64.zero) { $0 + durations[$1] }
        return q >= f ? quality : filled
    }

    /// Replace exactly one unpinned shot; no silent rebalancing of other
    /// user choices. Rebuild separately to optimize the full proposal.
    public static func replacing(_ old: DirectorRange, with replacement: DirectorRange,
                                 in draft: DirectorDraft) throws -> DirectorDraft {
        guard old != replacement, !old.overlaps(replacement), !draft.selection.pinned.contains(old), draft.shots.contains(where: { $0.range == old }),
              let new = draft.alternatives.first(where: { $0.range == replacement }),
              !draft.selection.excluded.contains(where: replacement.overlaps) else {
            throw DirectorError.incompatibleReplacement
        }
        let kept = draft.shots.filter { $0.range != old }
        guard !kept.contains(where: { $0.range.overlaps(replacement) }),
              kept.reduce(Int64.zero, { $0 + $1.range.duration }) + replacement.duration <= draft.budget.ticks
        else { throw DirectorError.incompatibleReplacement }
        // Explicit replace-and-keep survives rebuild. The previous range is
        // excluded, and the replacement becomes a user pin.
        var selection = draft.selection
        selection.excluded.insert(old)
        selection.pinned.insert(replacement)
        guard selection.excluded.count <= 256, selection.pinned.count <= maximumChoices else {
            throw DirectorError.incompatibleReplacement
        }
        let pinned = DirectorShot(range: new.range, representativeTick: new.representativeTick,
                                  score: new.score, reasons: new.reasons + [.userPinned])
        return DirectorDraft(scope: draft.scope, mode: draft.mode, budget: draft.budget,
                             selection: selection, alternatives: draft.alternatives,
                             shots: (kept + [pinned]).sorted { $0.range.start < $1.range.start },
                             evidenceSnapshot: draft.evidenceSnapshot)
    }
}
