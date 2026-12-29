// SPDX-License-Identifier: MIT
import Foundation

public enum DynamicCaptionEditError: LocalizedError, Equatable, Sendable {
    case stale, invalidGroup, overlappingPages, limit, noSegments, existingCaptions
    public var errorDescription: String? {
        switch self {
        case .stale: return "The transcript changed. Reopen the current selection."
        case .invalidGroup: return "Enter valid text and a nonempty source interval."
        case .overlappingPages: return "The edited interval overlaps another caption page. Adjust that boundary first."
        case .limit: return "This transcript exceeds the editable caption limits. Shorten the selection or text."
        case .noSegments: return "No local speech segments are available. No words or times were guessed."
        case .existingCaptions: return "Existing captions, including an empty edited track, are not replaced by recognition."
        }
    }
}

public extension DirectorSpeechEvidence {
    /// Build overlapping recognizer groups directly from the raw evidence;
    /// the older CaptionTimeline page grouper is deliberately not reused
    /// because its page seams are not observed word boundaries.
    func dynamicCues(style: DynamicCaptionStyle = .init()) throws -> [CaptionCue] {
        guard style.isValid else { throw DynamicCaptionEditError.invalidGroup }
        guard !segments.isEmpty else { throw DynamicCaptionEditError.noSegments }
        var groups: [DynamicCaptionGroup] = []
        for segment in segments {
            guard let text = DynamicCaptionText.clean(segment.text) else { throw DynamicCaptionEditError.invalidGroup }
            let observation = DynamicCaptionObservation(startTicks: segment.range.start, endTicks: segment.range.end,
                confidence: segment.recognitionConfidence, truncatedAtCaptureEnd: segment.truncatedAtCaptureEnd,
                captureStartTicks: capture.start, captureEndTicks: capture.end,
                reportedTimestampSeconds: segment.reportedTimestampSeconds, reportedDurationSeconds: segment.reportedDurationSeconds)
            let group = DynamicCaptionGroup(text: text, startTicks: segment.range.start, endTicks: segment.range.end,
                                            origin: .recognitionSegment, observation: observation)
            guard group.isValid else { throw DynamicCaptionEditError.invalidGroup }
            groups.append(group)
        }
        var pages: [CaptionCue] = []
        var page: [DynamicCaptionGroup] = []
        var end: Int64 = 0
        func flush() throws {
            guard !page.isEmpty else { return }
            let payload = DynamicCaptionPayload(groups: page, style: style)
            guard let start = page.first?.startTicks, payload.isValid(in: start..<end) else { throw DynamicCaptionEditError.limit }
            pages.append(.init(startTicks: start, durationTicks: end-start, text: payload.displayText, dynamic: payload))
            page.removeAll(keepingCapacity: true)
        }
        for group in groups {
            let overlap = !page.isEmpty && group.startTicks < end
            if !page.isEmpty && !overlap {
                let proposed = (page.map(\.text) + [group.text]).joined(separator: " ")
                // Soft page targets are editorial only. A long or overlapping
                // recognition group is never split to manufacture word timing.
                if group.startTicks - end > 360 || max(end, group.endTicks) - page[0].startTicks > 1800 ||
                    proposed.count > style.lineCharacterLimit * style.maximumLines ||
                    proposed.utf8.count > CaptionCue.maximumTextUTF8Bytes || page.count >= DynamicCaptionPayload.maximumGroupsPerCue {
                    try flush()
                }
            }
            if page.isEmpty { end = group.endTicks } else { end = max(end, group.endTicks) }
            page.append(group)
            guard page.count <= DynamicCaptionPayload.maximumGroupsPerCue else { throw DynamicCaptionEditError.limit }
        }
        try flush()
        var ids = Set<UUID>()
        try CaptionCue.validate(pages, start: capture.start, end: capture.end, seen: &ids)
        return pages
    }
}

/// One editor-local reversible draft. A host additionally binds native file
/// identity and workspace epoch across asynchronous prepare/save. Project
/// equality here prevents an old control callback applying to changed data.
public struct DynamicCaptionDraft: Equatable, Sendable {
    public let base: Project
    public let clip: Clip
    public let asset: MediaAsset
    public private(set) var cues: [CaptionCue]
    public private(set) var revision: UUID
    private var hasCaptionValue: Bool

    public init(project: Project, clipID: UUID, evidence: DirectorSpeechEvidence? = nil,
                style: DynamicCaptionStyle = .init()) throws {
        try project.validate()
        guard let clip = project.clips.first(where: { $0.id == clipID }), !clip.reversed,
              let asset = project.assets.first(where: { $0.id == clip.assetID }), asset.kind != .image,
              style.isValid else { throw DynamicCaptionEditError.stale }
        let cues: [CaptionCue]
        if let existing = asset.captionCues {
            guard evidence == nil else { throw DynamicCaptionEditError.existingCaptions }
            cues = existing // even [] is a deliberate user-owned value
        } else if let evidence {
            guard DirectorScope(asset: asset, clip: clip) == evidence.scope else { throw DynamicCaptionEditError.stale }
            cues = try evidence.dynamicCues(style: style)
        } else { cues = [] }
        try CaptionCue.validateObservationBounds(cues, assetDuration: asset.durationTicks)
        self.base = project; self.clip = clip; self.asset = asset; self.cues = cues; self.revision = UUID()
        self.hasCaptionValue = asset.captionCues != nil || evidence != nil
    }

    public var changed: Bool { asset.captionCues != (hasCaptionValue ? cues : nil) }

    public func payload(cueID: UUID) throws -> DynamicCaptionPayload {
        guard let cue = cues.first(where: { $0.id == cueID }) else { throw DynamicCaptionEditError.stale }
        return try cue.resolvedDynamicPayload()
    }

    private mutating func replace(cueID: UUID, groups: [DynamicCaptionGroup], style: DynamicCaptionStyle,
                                   expectedRevision: UUID) throws {
        guard expectedRevision == revision, let index = cues.firstIndex(where: { $0.id == cueID }),
              !groups.isEmpty else { throw DynamicCaptionEditError.stale }
        let ordered = groups.enumerated().sorted { a,b in
            a.element.startTicks == b.element.startTicks ? a.offset < b.offset : a.element.startTicks < b.element.startTicks
        }.map(\.element)
        guard let start = ordered.first?.startTicks, let end = ordered.map(\.endTicks).max(),
              start >= 0, end > start, end <= asset.durationTicks else { throw DynamicCaptionEditError.invalidGroup }
        let payload = DynamicCaptionPayload(groups: ordered, style: style)
        guard payload.isValid(in: start..<end) else { throw DynamicCaptionEditError.invalidGroup }
        var next = cues
        let fallback = payload.matchesFallback(next[index].text) ? next[index].text : payload.displayText
        next[index] = .init(id: cueID, startTicks: start, durationTicks: end-start, text: fallback, dynamic: payload)
        next.sort { $0.startTicks < $1.startTicks }
        try admit(next)
    }

    private mutating func admit(_ next: [CaptionCue]) throws {
        var seen = Set<UUID>()
        do { try CaptionCue.validate(next, start: 0, end: asset.durationTicks, seen: &seen) }
        catch TimelineError.unsortedOrOverlappingCaptions { throw DynamicCaptionEditError.overlappingPages }
        try CaptionCue.validateObservationBounds(next, assetDuration: asset.durationTicks)
        guard next != cues else { return }
        cues = next; hasCaptionValue = true; revision = UUID()
    }

    public mutating func correct(cueID: UUID, groupID: UUID, text: String, start: Int64, end: Int64,
                                 expectedRevision: UUID) throws {
        guard expectedRevision == revision else { throw DynamicCaptionEditError.stale }
        let prior = try payload(cueID: cueID)
        guard let index = prior.groups.firstIndex(where: { $0.id == groupID }),
              let edited = prior.groups[index].corrected(text: text, start: start, end: end) else {
            throw DynamicCaptionEditError.invalidGroup
        }
        var groups = prior.groups; groups[index] = edited
        try replace(cueID: cueID, groups: groups, style: prior.style, expectedRevision: expectedRevision)
    }

    /// Explicit human split: both corrected pieces retain the indivisible
    /// original ASR observation, but their new intervals are manual evidence.
    public mutating func split(cueID: UUID, groupID: UUID, at tick: Int64, leftText: String, rightText: String,
                               expectedRevision: UUID) throws {
        guard expectedRevision == revision else { throw DynamicCaptionEditError.stale }
        let prior = try payload(cueID: cueID)
        guard let index = prior.groups.firstIndex(where: { $0.id == groupID }),
              let a = DynamicCaptionText.clean(leftText), let b = DynamicCaptionText.clean(rightText) else { throw DynamicCaptionEditError.invalidGroup }
        let group = prior.groups[index]
        guard group.startTicks < tick, tick < group.endTicks else { throw DynamicCaptionEditError.invalidGroup }
        let left = DynamicCaptionGroup(id: group.id, text: a, startTicks: group.startTicks, endTicks: tick, origin: .manual,
                                      observation: group.observation, textEdited: true, timingEdited: true)
        let right = DynamicCaptionGroup(text: b, startTicks: tick, endTicks: group.endTicks, origin: .manual,
                                       observation: group.observation, textEdited: true, timingEdited: true)
        var groups = prior.groups; groups.replaceSubrange(index...index, with: [left,right])
        try replace(cueID: cueID, groups: groups, style: prior.style, expectedRevision: expectedRevision)
    }

    public mutating func setStyle(_ style: DynamicCaptionStyle, cueID: UUID? = nil,
                                  expectedRevision: UUID) throws {
        guard expectedRevision == revision, style.isValid else { throw DynamicCaptionEditError.stale }
        guard cueID.map({ id in cues.contains { $0.id == id } }) ?? true else { throw DynamicCaptionEditError.stale }
        let next = try cues.map { cue -> CaptionCue in
            guard cueID == nil || cue.id == cueID else { return cue }
            let current = try cue.resolvedDynamicPayload()
            let value = DynamicCaptionPayload(groups: current.groups, style: style)
            return .init(id: cue.id, startTicks: cue.startTicks, durationTicks: cue.durationTicks, text: cue.text, dynamic: value)
        }
        try admit(next)
    }

    public mutating func addManual(text: String, start: Int64, end: Int64, style: DynamicCaptionStyle = .init(),
                                   expectedRevision: UUID) throws {
        guard expectedRevision == revision, let text = DynamicCaptionText.clean(text),
              start >= 0, end > start, end <= asset.durationTicks, style.isValid else { throw DynamicCaptionEditError.invalidGroup }
        let group = DynamicCaptionGroup(text: text, startTicks: start, endTicks: end, origin: .manual,
                                        textEdited: true, timingEdited: true)
        let payload = DynamicCaptionPayload(groups: [group], style: style)
        var next = cues
        next.append(.init(startTicks: start, durationTicks: end-start, text: text, dynamic: payload))
        next.sort { $0.startTicks < $1.startTicks }
        try admit(next)
    }

    public mutating func remove(cueID: UUID, groupID: UUID, expectedRevision: UUID) throws {
        guard expectedRevision == revision else { throw DynamicCaptionEditError.stale }
        let prior = try payload(cueID: cueID)
        guard prior.groups.contains(where: { $0.id == groupID }) else { throw DynamicCaptionEditError.stale }
        let remaining = prior.groups.filter { $0.id != groupID }
        if remaining.isEmpty { try admit(cues.filter { $0.id != cueID }) }
        else { try replace(cueID: cueID, groups: remaining, style: prior.style, expectedRevision: expectedRevision) }
    }

    /// One project-value transaction. Full-asset replacement avoids cloning
    /// partially cut cue payloads; the ordinary partial editor needs the
    /// dynamicFragment helper at its existing two fragment call sites.
    public func applying(to current: Project, expectedRevision: UUID) throws -> Project {
        guard expectedRevision == revision, current == base else { throw DynamicCaptionEditError.stale }
        guard changed else { return current }
        var candidate = current
        try candidate.replaceCaptions(assetID: asset.id, sourceStartTicks: 0,
                                      sourceDurationTicks: asset.durationTicks, with: cues)
        return candidate
    }
}
