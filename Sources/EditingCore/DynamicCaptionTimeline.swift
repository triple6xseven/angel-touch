// SPDX-License-Identifier: MIT
import Foundation

public enum DynamicCaptionTimelineError: LocalizedError, Equatable, Sendable {
    case tooComplex, invalidClock
    public var errorDescription: String? {
        switch self {
        case .tooComplex: return "Too many simultaneous or projected caption groups. Shorten this montage."
        case .invalidClock: return "The dynamic caption interval cannot be represented on this timeline."
        }
    }
}

/// The same group may appear in several timeline clips. Never key a render
/// or a delayed command by text, a array position, or a repeated word alone.
public struct DynamicCaptionOccurrence: Hashable, Sendable {
    public let clipID: UUID
    public let cueID: UUID
    public let groupID: UUID
}

public struct DynamicCaptionProjectedGroup: Equatable, Sendable {
    public let identity: DynamicCaptionOccurrence
    public let group: DynamicCaptionGroup
    public let timeline: Range<Int64>
}

public struct DynamicCaptionProjectedPage: Equatable, Sendable {
    public let clipID: UUID
    public let cueID: UUID
    public let track: Int
    public let timeline: Range<Int64>
    public let style: DynamicCaptionStyle
    public let groups: [DynamicCaptionProjectedGroup]
    public let legacy: Bool
    fileprivate let clock: ClipTimeMap
}

public struct DynamicCaptionRunState: Equatable, Sendable {
    public let identity: DynamicCaptionOccurrence
    public let text: String
    public let isActive: Bool
    /// Deterministic source-relative 0...1 ease within the *active* interval.
    /// A positive minimum keeps a one-frame accent visible. Reduce Motion
    /// only disables interpolation; it never changes the active group.
    public let emphasis: Double
}

public struct DynamicCaptionPageState: Equatable, Sendable {
    public let clipID: UUID
    public let cueID: UUID
    public let track: Int
    public let style: DynamicCaptionStyle
    public let runs: [DynamicCaptionRunState]
}

/// Immutable project-clock plan. Frame animation never introduces extra
/// timestamps, and no texture is retained per frame. A bounded interval
/// index finds all visible pages at a common project tick in O(log n + k).
public struct DynamicCaptionTimeline: Equatable, Sendable {
    public static let maximumPages = 4096
    public static let maximumGroups = 16_384
    public static let maximumSimultaneousPages = 8
    public static let maximumProjectedTextBytes = 2 * 1024 * 1024
    public static let frameTicks = CaptionBurnPlan.frameTicks
    public let durationTicks: Int64
    public let pages: [DynamicCaptionProjectedPage]
    /// Positive source groups can collapse under a faster clip, or miss the
    /// 30fps output grid altogether. Expose that loss, never silently stretch.
    public let collapsedGroups: [DynamicCaptionOccurrence]
    public let unsampledGroups: [DynamicCaptionOccurrence]
    private struct Span: Equatable, Sendable {
        let range: Range<Int64>
        let pages: [Int]
    }
    private let spans: [Span]

    public static func prepare(project: Project, legacyStyle: CaptionBurnStyle = .classic) throws -> Self {
        try project.validate()
        try project.validateDynamicCaptionObservations()
        let fallback: DynamicCaptionStyle
        switch legacyStyle {
        case .classic: fallback = .init(preset:.studio)
        case .bold: fallback = .init(preset:.kinetic)
        case .minimal: fallback = .init(preset:.editorial)
        }
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        var duration: Int64 = 0
        var pages: [DynamicCaptionProjectedPage] = []
        var collapsed: [DynamicCaptionOccurrence] = [], unsampled: [DynamicCaptionOccurrence] = []
        var totalGroups = 0, textBytes = 0
        for clip in project.clips {
            try Task.checkCancellation()
            guard let map = clip.timeMap else { throw DynamicCaptionTimelineError.invalidClock }
            duration = max(duration, map.timelineEnd)
            guard let asset = assets[clip.assetID], asset.kind != .image,
                  let cues = asset.captionCues, !cues.isEmpty else { continue }
            var lo = 0, hi = cues.count
            while lo < hi {
                let m = lo + (hi-lo)/2
                if try cues[m].checkedEndTicks() <= map.sourceStart { lo = m + 1 } else { hi = m }
            }
            for i in lo..<cues.count {
                let cue = cues[i]
                guard cue.startTicks < map.sourceEnd else { break }
                let a = max(map.sourceStart, cue.startTicks), b = min(map.sourceEnd, try cue.checkedEndTicks())
                guard a < b else { continue }
                let payload = try cue.resolvedDynamicPayload(style:fallback)
                let intersecting = payload.groups(intersecting: a..<b)
                guard !intersecting.isEmpty else { continue }
                guard !clip.reversed else { throw CaptionTimelineError.reversedCaption }
                var groups: [DynamicCaptionProjectedGroup] = []
                for group in intersecting {
                    let l = max(a, group.startTicks), r = min(b, group.endTicks)
                    let identity = DynamicCaptionOccurrence(clipID: clip.id, cueID: cue.id, groupID: group.id)
                    totalGroups += 1
                    guard totalGroups <= maximumGroups else { throw DynamicCaptionTimelineError.tooComplex }
                    guard let range = map.timelineRange(forSourceRange: l..<r) else {
                        collapsed.append(identity); continue
                    }
                    // A ceil frame boundary with checked arithmetic; the
                    // exact projected interval is retained for transcript UI.
                    let remainder = range.lowerBound % frameTicks
                    let (firstFrame, overflow) = range.lowerBound.addingReportingOverflow(remainder == 0 ? 0 : frameTicks-remainder)
                    if overflow || firstFrame >= range.upperBound { unsampled.append(identity) }
                    textBytes += group.text.utf8.count
                    guard textBytes <= maximumProjectedTextBytes else { throw DynamicCaptionTimelineError.tooComplex }
                    groups.append(.init(identity: identity, group: group, timeline: range))
                }
                guard !groups.isEmpty, let range = map.timelineRange(forSourceRange: a..<b) else { continue }
                guard pages.count < maximumPages else { throw DynamicCaptionTimelineError.tooComplex }
                pages.append(.init(clipID: clip.id, cueID: cue.id, track: clip.track,
                                   timeline: range, style: payload.style, groups: groups, legacy: cue.dynamic == nil, clock: map))
            }
        }
        // Stable identity is only the final tie-breaker; ordinary visible
        // order follows timeline track order then source page time.
        pages.sort { a,b in
            if a.track != b.track { return a.track < b.track }
            if a.timeline.lowerBound != b.timeline.lowerBound { return a.timeline.lowerBound < b.timeline.lowerBound }
            if a.timeline.upperBound != b.timeline.upperBound { return a.timeline.upperBound < b.timeline.upperBound }
            return a.cueID.uuidString < b.cueID.uuidString
        }
        struct Edge { let tick: Int64; let index: Int; let starts: Bool }
        var edges = pages.enumerated().flatMap { i,page in
            [Edge(tick: page.timeline.lowerBound, index: i, starts: true), Edge(tick: page.timeline.upperBound, index: i, starts: false)]
        }
        edges.sort { a,b in a.tick == b.tick ? (!a.starts && b.starts) : a.tick < b.tick }
        var spans: [Span] = []
        var active = Set<Int>(), cursor = 0
        var previous: Int64 = 0
        while cursor < edges.count {
            let tick = edges[cursor].tick
            if previous < tick && !active.isEmpty { spans.append(.init(range: previous..<tick, pages: active.sorted())) }
            while cursor < edges.count && edges[cursor].tick == tick {
                let edge = edges[cursor]
                if edge.starts { active.insert(edge.index) } else { active.remove(edge.index) }
                cursor += 1
            }
            guard active.count <= maximumSimultaneousPages else { throw DynamicCaptionTimelineError.tooComplex }
            previous = tick
        }
        return .init(durationTicks: duration, pages: pages, collapsedGroups: collapsed, unsampledGroups: unsampled, spans: spans)
    }

    /// The displayed video frame's 30fps tick is shared by preview and burn.
    /// The transcript can also request exact (not sampled) project-time state.
    public func frameState(atProjectTick tick: Int64, reduceMotion: Bool = false) -> [DynamicCaptionPageState] {
        guard tick >= 0, tick < durationTicks else { return [] }
        return state(atProjectTick: tick - tick % Self.frameTicks, reduceMotion: reduceMotion)
    }

    public func state(atProjectTick tick: Int64, reduceMotion: Bool = false) -> [DynamicCaptionPageState] {
        guard tick >= 0, tick < durationTicks else { return [] }
        var lo = 0, hi = spans.count
        while lo < hi {
            let m = lo + (hi-lo)/2
            if spans[m].range.lowerBound <= tick { lo = m+1 } else { hi = m }
        }
        guard lo > 0, spans[lo-1].range.contains(tick) else { return [] }
        return spans[lo-1].pages.map { index in
            let page = pages[index]
            let source = page.clock.sourceSample(atTimelineTick: tick)
            let runs = page.groups.map { projected -> DynamicCaptionRunState in
                let active = !page.legacy && projected.timeline.contains(tick)
                let emphasis: Double
                if !active { emphasis = 0 }
                else if reduceMotion || page.style.animation == .none { emphasis = 1 }
                else if let source {
                    // Membership above is canonical floor projection. An
                    // inverse-sampled tick may lie one source tick before the
                    // group; only the phase (never membership) is clamped.
                    let elapsed = max(Int64.zero, source - projected.group.startTicks)
                    let remaining = max(Int64.zero, projected.group.endTicks - source)
                    let x = min(1.0, Double(min(elapsed,remaining))/60.0)
                    emphasis = 0.65 + 0.35*x*x*(3-2*x)
                } else { emphasis = 1 }
                return .init(identity: projected.identity, text: projected.group.text, isActive: active, emphasis: emphasis)
            }
            return .init(clipID: page.clipID, cueID: page.cueID, track: page.track, style: page.style, runs: runs)
        }
    }
}
