// SPDX-License-Identifier: MIT
import Foundation

/// A read-only find operation over a single presentation snapshot. All positions
/// are edit-clock samples. A match does not assert that a codec decoded a frame.
public enum TimelineFind {
    public enum Scope: String, CaseIterable, Sendable {
        case all, atPlayhead, sameFile, match
    }

    public enum Feature: String, CaseIterable, Sendable {
        case all, captions, effects, color, masks, framing, speed, mix, reverse

        fileprivate func accepts(_ edits: [ClipAdjustment]) -> Bool {
            switch self {
            case .all, .captions: true
            case .effects: edits.contains { if case .picture = $0 { return true }; return false }
            case .color: edits.contains(.colorGrade)
            case .masks: edits.contains(.privacyMask) || edits.contains(.chromaKey) ||
                edits.contains(.backgroundRepair) || edits.contains(.subjectCutout)
            case .framing: edits.contains(.crop) || edits.contains(.multiView) || edits.contains(.cameraMotion)
            case .speed: edits.contains(.velocity) || edits.contains(.speed)
            case .mix: edits.contains(.audioMix)
            case .reverse: edits.contains(.reverse)
            }
        }
    }

    public struct Query: Equatable, Sendable {
        public var text: String
        public var scope: Scope
        public var feature: Feature
        public var track: Int?
        public var kind: MediaAsset.Kind?
        /// Optional explicit source position in Match frame. Nil samples the selection at the playhead.
        public var sourceTick: Int64?

        public init(text: String = "", scope: Scope = .all, feature: Feature = .all,
                    track: Int? = nil, kind: MediaAsset.Kind? = nil, sourceTick: Int64? = nil) {
            self.text = text
            self.scope = scope
            self.feature = feature
            self.track = track
            self.kind = kind
            self.sourceTick = sourceTick
        }
    }

    public struct Hit: Identifiable, Sendable {
        public struct ID: Hashable, Sendable {
            let clip: UUID
            let cue: UUID?
        }
        public var id: ID { ID(clip: clipID, cue: caption?.id) }
        public let clipID: UUID
        public let track: Int
        public let tick: Int64
        public let sourceTick: Int64
        public let caption: CaptionCue?
    }

    public struct Results: Sendable {
        public fileprivate(set) var hits: [Hit] = []
        public fileprivate(set) var truncated = false
    }

    /// Keep a generous bound on subtitle expansion when one recording has been
    /// reused many times. A normal file search emits only one row per clip.
    public static let captionLimit = 4_096

    public static func run(_ query: Query, in index: TimelinePresentationIndex,
                           selectedID: UUID?, current: Int64) -> Results {
        let selection = selectedID.flatMap { index[$0] }
        let sampleAtPlayhead = selection?.clip.timeMap?.sourceSample(atTimelineTick: current)
        let sourceTick = query.sourceTick ?? sampleAtPlayhead
        if query.scope == .match && (sourceTick == nil || selection == nil) { return Results() }
        if query.scope == .sameFile && selection == nil { return Results() }
        if query.scope == .atPlayhead && !(0..<index.duration).contains(current) { return Results() }
        let text = normalize(query.text)
        let styleText = text.replacingOccurrences(of: " ", with: "")
        let styles = Set(TimedPictureEffect.Style.allCases.filter { normalize($0.rawValue).contains(styleText) })
        var names: [UUID: Bool] = [:]
        var subtitles: [UUID: [CaptionCue]] = [:]
        var cueTextMatches: [UUID: Bool] = [:]
        var output = Results()
        var cueCount = 0

        lanes: for lane in index.lanes where query.track == nil || query.track == lane.track {
            let entries = query.scope == .atPlayhead ? lane.entries(in: current..<(current + 1)) : lane.entries[...]
            for entry in entries {
                if Task.isCancelled { return Results() }
                let clip = entry.clip
                var fixedTick: Int64?
                switch query.scope {
                case .sameFile, .match:
                    guard selection?.clip.assetID == clip.assetID else { continue }
                case .atPlayhead:
                    guard entry.range.contains(current) else { continue }
                    fixedTick = current
                case .all: break
                }
                guard let asset = index.assets[clip.assetID],
                      query.kind == nil || query.kind == asset.kind,
                      query.feature.accepts(entry.adjustments), let map = clip.timeMap else { continue }
                if query.scope == .match, let sourceTick {
                    let keepCurrent = clip.id == selectedID && sourceTick == sampleAtPlayhead
                    guard let match = keepCurrent ? current : firstSample(sourceTick, in: map) else { continue }
                    fixedTick = match
                }

                if names[asset.id] == nil {
                    names[asset.id] = text.isEmpty || normalize(asset.filename).contains(text)
                }
                // Use the same active clip-span edits as the timeline badge. Retained
                // recipes outside a trim and zero-strength curves must not appear
                // as current effects or produce a misleading style-name match.
                let named = names[asset.id] == true || entry.adjustments.contains {
                    if case let .picture(style) = $0 { return styles.contains(style) }
                    return false
                }
                if named && query.feature != .captions {
                    let tick = fixedTick ?? entry.range.lowerBound
                    if let sample = map.sourceSample(atTimelineTick: tick) {
                        output.hits.append(Hit(clipID: clip.id, track: lane.track, tick: tick,
                                               sourceTick: sample, caption: nil))
                    }
                    continue
                }

                // After a confirmed overflow, later filename/effect matches
                // still qualify, but no further cue expansion is necessary.
                guard !output.truncated, !clip.reversed, let all = asset.captionCues, !all.isEmpty else { continue }
                let filterAll = fixedTick == nil && !text.isEmpty
                if filterAll && subtitles[asset.id] == nil {
                    var matching: [CaptionCue] = []
                    for cue in all {
                        if Task.isCancelled { return Results() }
                        if normalize(cue.text).contains(text) { matching.append(cue) }
                    }
                    subtitles[asset.id] = matching
                }
                let cues = filterAll ? subtitles[asset.id] ?? [] : all
                let candidates = cueCandidates(in: cues, map: map, at: fixedTick)
                for cue in cues[candidates] {
                    if Task.isCancelled { return Results() }
                    if cue.startTicks >= map.sourceEnd { break }
                    guard let end = try? cue.checkedEndTicks(),
                          let span = map.timelineRange(forSourceRange: cue.startTicks..<end) else { continue }
                    let tick = fixedTick ?? span.lowerBound
                    guard span.contains(tick), let sample = map.sourceSample(atTimelineTick: tick) else { continue }
                    if fixedTick != nil, !text.isEmpty {
                        let matches = cueTextMatches[cue.id] ?? normalize(cue.text).contains(text)
                        cueTextMatches[cue.id] = matches
                        guard matches else { continue }
                    }
                    guard cueCount < captionLimit else {
                        output.truncated = true
                        if query.feature == .captions { break lanes }
                        break
                    }
                    output.hits.append(Hit(clipID: clip.id, track: lane.track, tick: tick,
                                           sourceTick: sample, caption: cue))
                    cueCount += 1
                }
            }
        }
        output.hits.sort {
            $0.tick == $1.tick ? $0.track < $1.track : $0.tick < $1.tick
        }
        return output
    }

    private static func normalize(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    // Validated source cues remain disjoint and ordered after projection.
    // Use their projected ends because accelerated playback can collapse a
    // cue or place its start before the corresponding source sample.
    static func cueCandidates<C: RandomAccessCollection>(in cues: C, map: ClipTimeMap,
                                                          at tick: Int64?) -> Range<Int>
    where C.Element == CaptionCue, C.Index == Int {
        let target = tick ?? map.timelineStart
        guard !map.reversed, target >= map.timelineStart, target < map.timelineEnd else {
            return cues.endIndex..<cues.endIndex
        }
        var low = cues.startIndex, high = cues.endIndex
        while low < high {
            let middle = low + (high - low) / 2
            if let end = try? cues[middle].checkedEndTicks(),
               let projected = map.timelineBoundary(atSourceTick: min(map.sourceEnd, max(map.sourceStart, end))),
               projected <= target {
                low = middle + 1
            } else {
                high = middle
            }
        }
        // For a fixed clock position only the first end strictly after the
        // tick can match. The caller still rejects gaps and zero-width cues.
        let upper = tick != nil && low < cues.endIndex ? low + 1 : cues.endIndex
        return low..<upper
    }

    /// Rounding timelineBoundary(atSourceTick:) can point at an earlier
    /// sample, and fast sections can skip a sample altogether. Search in
    /// playback order and verify the actual forward or reverse readback.
    private static func firstSample(_ source: Int64, in map: ClipTimeMap) -> Int64? {
        guard source >= map.sourceStart, source < map.sourceEnd else { return nil }
        var low = map.timelineStart, high = map.timelineEnd
        while low < high {
            let middle = low + (high - low) / 2
            guard let sample = map.sourceSample(atTimelineTick: middle) else { return nil }
            if (map.reversed ? sample > source : sample < source) { low = middle + 1 }
            else { high = middle }
        }
        return map.sourceSample(atTimelineTick: low) == source ? low : nil
    }
}
