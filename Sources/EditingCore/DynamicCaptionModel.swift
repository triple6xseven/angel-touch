// SPDX-License-Identifier: MIT
import Foundation

/// Every recognizer segment is one group, whether its text is one word or
/// several. Manual corrections never invent word-level ASR timing.
public enum DynamicCaptionGroupOrigin: String, Codable, Equatable, Sendable {
    case recognitionSegment, legacyCue, manual
}

public struct DynamicCaptionObservation: Codable, Equatable, Sendable {
    public let id: UUID
    public let startTicks: Int64
    public let endTicks: Int64
    public let confidence: Double?
    public let captureStartTicks: Int64
    public let captureEndTicks: Int64
    public let reportedTimestampSeconds: Double
    public let reportedDurationSeconds: Double
    public let truncatedAtCaptureEnd: Bool

    public init(id: UUID = UUID(), startTicks: Int64, endTicks: Int64,
                confidence: Double?, truncatedAtCaptureEnd: Bool,
                captureStartTicks: Int64, captureEndTicks: Int64,
                reportedTimestampSeconds: Double, reportedDurationSeconds: Double) {
        self.id = id; self.startTicks = startTicks; self.endTicks = endTicks
        self.confidence = confidence; self.truncatedAtCaptureEnd = truncatedAtCaptureEnd
        self.captureStartTicks = captureStartTicks; self.captureEndTicks = captureEndTicks
        self.reportedTimestampSeconds = reportedTimestampSeconds
        self.reportedDurationSeconds = reportedDurationSeconds
    }

    var isValid: Bool {
        guard captureStartTicks >= 0, captureEndTicks > captureStartTicks,
              captureEndTicks - captureStartTicks <= DirectorSpeechEvidence.maximumCaptureTicks,
              startTicks >= captureStartTicks, endTicks > startTicks, endTicks <= captureEndTicks,
              reportedTimestampSeconds.isFinite, reportedTimestampSeconds >= 0,
              reportedDurationSeconds.isFinite, reportedDurationSeconds > 0,
              reportedDurationSeconds <= Double(DirectorSpeechEvidence.maximumCaptureTicks)/Double(Project.timescale)+1,
              reportedTimestampSeconds + reportedDurationSeconds > reportedTimestampSeconds,
              (confidence.map { $0.isFinite && (0...1).contains($0) } ?? true) else { return false }
        let scale = Double(Project.timescale)
        func tick(_ seconds: Double, rounding: FloatingPointRoundingRule) -> Int64? {
            let value = seconds * scale
            guard value.isFinite, value >= 0 else { return nil }
            let nearest = value.rounded()
            return Int64(exactly: abs(value - nearest) < 1e-7 ? nearest : value.rounded(rounding))
        }
        let duration = captureEndTicks - captureStartTicks
        guard let low = tick(reportedTimestampSeconds, rounding: .down), low < duration,
              let high = tick(reportedTimestampSeconds + reportedDurationSeconds, rounding: .up), high > low else { return false }
        return startTicks == captureStartTicks + low && endTicks == captureStartTicks + min(high, duration) &&
            truncatedAtCaptureEnd == (high > duration)
    }
}

public struct DynamicCaptionGroup: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let startTicks: Int64
    public let endTicks: Int64
    public let origin: DynamicCaptionGroupOrigin
    /// Immutable recognition evidence, not confidence in edited wording or
    /// the accuracy of the timestamp. A manual split can reference the same
    /// observed group in both resulting pieces.
    public let observation: DynamicCaptionObservation?
    public let textEdited: Bool
    public let timingEdited: Bool
    public let clippedBySelection: Bool

    public init(id: UUID = UUID(), text: String, startTicks: Int64, endTicks: Int64,
                origin: DynamicCaptionGroupOrigin, observation: DynamicCaptionObservation? = nil,
                textEdited: Bool = false, timingEdited: Bool = false, clippedBySelection: Bool = false) {
        self.id = id; self.text = text; self.startTicks = startTicks; self.endTicks = endTicks
        self.origin = origin; self.observation = observation; self.textEdited = textEdited
        self.timingEdited = timingEdited; self.clippedBySelection = clippedBySelection
    }

    public var isValid: Bool {
        guard startTicks >= 0, endTicks > startTicks,
              DynamicCaptionText.clean(text) == text,
              observation?.isValid != false,
              origin != .recognitionSegment || observation != nil,
              origin != .legacyCue || observation == nil else { return false }
        if let observation, !timingEdited {
            if clippedBySelection {
                guard observation.startTicks <= startTicks, endTicks <= observation.endTicks else { return false }
            } else if startTicks != observation.startTicks || endTicks != observation.endTicks { return false }
        }
        return true
    }

    /// Recognition confidence is about the original recognizer output. Do
    /// not re-label manually changed text/times as a confident ASR result.
    public var originalRecognitionConfidence: Double? { observation?.confidence }
    public var displayedRecognitionConfidence: Double? {
        origin == .recognitionSegment && !textEdited && !timingEdited ? observation?.confidence : nil
    }

    func corrected(text: String, start: Int64, end: Int64) -> Self? {
        guard let cleaned = DynamicCaptionText.clean(text) else { return nil }
        let result = Self(id: id, text: cleaned, startTicks: start, endTicks: end,
                          origin: origin, observation: observation,
                          textEdited: textEdited || cleaned != self.text,
                          timingEdited: timingEdited || start != startTicks || end != endTicks,
                          clippedBySelection: clippedBySelection)
        return result.isValid ? result : nil
    }

    func clipped(to range: Range<Int64>) -> Self? {
        let start = max(startTicks, range.lowerBound), end = min(endTicks, range.upperBound)
        guard start < end else { return nil }
        return Self(id: id, text: text, startTicks: start, endTicks: end, origin: origin,
                    observation: observation, textEdited: textEdited, timingEdited: timingEdited,
                    clippedBySelection: clippedBySelection || start != startTicks || end != endTicks)
    }
}

/// Canonical group text. Sanitization does not split grapheme clusters or
/// derive timestamps from whitespace, punctuation, emoji or Unicode length.
public enum DynamicCaptionText {
    public static func clean(_ input: String) -> String? {
        guard !input.isEmpty, input.utf8.count <= CaptionCue.maximumTextUTF8Bytes else { return nil }
        let safe = String(input.unicodeScalars.map { scalar in
            scalar.value < 32 || (127...159).contains(scalar.value) ? " " : String(scalar)
        }.joined())
        let result = safe.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return result.isEmpty ? nil : result
    }
}

public enum DynamicCaptionPreset: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case studio, kinetic, neon, editorial
}
public enum DynamicCaptionAnimation: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case none, fade, pop, rise
}
public struct DynamicCaptionRGB: Codable, Equatable, Hashable, Sendable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8
    public init(_ red: UInt8, _ green: UInt8, _ blue: UInt8) { self.red = red; self.green = green; self.blue = blue }
}

/// Position is a normalized anchor inside the renderer's safe rectangle, not
/// an unrestricted pixel offset. Font scale is a bounded percentage of the
/// preset's canvas-relative size. Style changes do not affect timing.
public struct DynamicCaptionStyle: Codable, Equatable, Hashable, Sendable {
    public var preset: DynamicCaptionPreset
    public var activeColor: DynamicCaptionRGB
    public var animation: DynamicCaptionAnimation
    public var sizePercent: Int
    public var horizontalPosition: Int
    public var verticalPosition: Int
    public var lineCharacterLimit: Int
    public var maximumLines: Int

    public init(preset: DynamicCaptionPreset = .studio) {
        self.preset = preset
        sizePercent = 100; horizontalPosition = 500; verticalPosition = 900
        lineCharacterLimit = 32; maximumLines = 2
        switch preset {
        case .studio: activeColor = .init(255, 222, 90); animation = .fade
        case .kinetic: activeColor = .init(104, 255, 126); animation = .pop; lineCharacterLimit = 20
        case .neon: activeColor = .init(96, 235, 255); animation = .rise; lineCharacterLimit = 24
        case .editorial: activeColor = .init(255, 162, 174); animation = .none; lineCharacterLimit = 42
        }
    }

    public var isValid: Bool {
        (70...150).contains(sizePercent) && (0...1000).contains(horizontalPosition) &&
        (0...1000).contains(verticalPosition) && (12...48).contains(lineCharacterLimit) && (1...3).contains(maximumLines)
    }
}

/// Optional payload of an ordinary legacy-compatible source-time cue. Groups
/// can overlap; equal-start groups retain the supplied recognizer order. An
/// inactive gap between groups is never interpreted as a spoken word.
public struct DynamicCaptionPayload: Codable, Equatable, Sendable {
    public static let maximumGroupsPerCue = 128
    public static let maximumGroupsPerAsset = 4096
    public static let maximumGroupTextBytesPerAsset = 512 * 1024
    public let groups: [DynamicCaptionGroup]
    public let style: DynamicCaptionStyle

    public init(groups: [DynamicCaptionGroup], style: DynamicCaptionStyle) {
        self.groups = groups; self.style = style
    }
    public var displayText: String { groups.map(\.text).joined(separator: " ") }
    /// A page can span an inactive gap. Only groups whose effective source
    /// intervals intersect the selected slice may appear in its projection.
    func groups(intersecting range: Range<Int64>) -> [DynamicCaptionGroup] {
        groups.filter { $0.startTicks < range.upperBound && range.lowerBound < $0.endTicks }
    }

    /// Promoting a legacy cue for styling need not rewrite its plain/SRT
    /// fallback whitespace. Its single legacy group uses normalized layout
    /// text; a human text correction creates a new explicit fallback.
    func matchesFallback(_ text: String) -> Bool {
        if text == displayText { return true }
        return groups.count == 1 && groups[0].origin == .legacyCue && !groups[0].textEdited &&
            DynamicCaptionText.clean(text) == displayText
    }

    public func isValid(in range: Range<Int64>) -> Bool {
        guard style.isValid, !groups.isEmpty, groups.count <= Self.maximumGroupsPerCue,
              Set(groups.map(\.id)).count == groups.count,
              groups.allSatisfy({ $0.isValid && range.lowerBound <= $0.startTicks && $0.endTicks <= range.upperBound }),
              displayText.utf8.count <= CaptionCue.maximumTextUTF8Bytes,
              zip(groups, groups.dropFirst()).allSatisfy({ $0.0.startTicks <= $0.1.startTicks }) else { return false }
        return true
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        style = try c.decode(DynamicCaptionStyle.self, forKey: .style)
        var list = try c.nestedUnkeyedContainer(forKey: .groups)
        if let count = list.count, count > Self.maximumGroupsPerCue {
            throw TimelineError.captionLimitExceeded
        }
        guard style.isValid else { throw TimelineError.invalidCaptionText }
        var values: [DynamicCaptionGroup] = [], bytes = 0
        while !list.isAtEnd {
            guard values.count < Self.maximumGroupsPerCue else { throw TimelineError.captionLimitExceeded }
            let group = try list.decode(DynamicCaptionGroup.self)
            guard group.isValid else { throw TimelineError.invalidCaptionText }
            bytes += group.text.utf8.count + (values.isEmpty ? 0 : 1)
            guard bytes <= CaptionCue.maximumTextUTF8Bytes else { throw TimelineError.captionLimitExceeded }
            values.append(group)
        }
        guard !values.isEmpty else { throw TimelineError.invalidCaptionText }
        groups = values
    }
    private enum CodingKeys: String, CodingKey { case groups, style }
}

public extension CaptionCue {
    /// Full-asset bounds rather than replacement-slice bounds: a clipped
    /// fragment may retain an observation outside its effective cue range.
    static func validateObservationBounds(_ cues: [CaptionCue], assetDuration: Int64) throws {
        var observations: [UUID: DynamicCaptionObservation] = [:]
        for cue in cues {
            for group in cue.dynamic?.groups ?? [] {
                guard let value = group.observation else { continue }
                guard value.captureEndTicks <= assetDuration,
                      observations[value.id].map({ $0 == value }) ?? true else { throw TimelineError.invalidCaptionText }
                observations[value.id] = value
            }
        }
    }

    /// A v2 renderer projects each individual group, not the plain fallback
    /// string. Untimed legacy text is one indivisible cue-level group.
    func resolvedDynamicPayload(style: DynamicCaptionStyle = .init()) throws -> DynamicCaptionPayload {
        if let dynamic { return dynamic }
        guard let groupText = DynamicCaptionText.clean(text) else { throw TimelineError.invalidCaptionText }
        let end = try checkedEndTicks()
        let group = DynamicCaptionGroup(id: id, text: groupText, startTicks: startTicks, endTicks: end, origin: .legacyCue)
        return .init(groups: [group], style: style)
    }

    /// Partial transcript replacement must use this operation in the shared
    /// Project editor. Observed intervals survive any clipping unchanged;
    /// the effective range and plain fallback text describe this fragment.
    func dynamicFragment(in range: Range<Int64>, id: UUID) throws -> CaptionCue? {
        let end = try checkedEndTicks()
        let left = max(startTicks, range.lowerBound), right = min(end, range.upperBound)
        guard left < right else { return nil }
        guard let dynamic else { return .init(id: id, startTicks: left, durationTicks: right-left, text: text) }
        let groups = dynamic.groups.compactMap { $0.clipped(to: left..<right) }
        guard !groups.isEmpty else { return nil }
        let payload = DynamicCaptionPayload(groups: groups, style: dynamic.style)
        guard payload.isValid(in: left..<right) else { throw TimelineError.invalidCaptionText }
        let fallback = payload.matchesFallback(text) ? text : payload.displayText
        return .init(id: id, startTicks: left, durationTicks: right-left, text: fallback, dynamic: payload)
    }
}

public extension Project {
    /// Host must gate the next persisted project format on this capability;
    /// older readers that ignore optional caption fields must not reopen and
    /// silently erase dynamic styling/timestamps. Legacy cues stay in v1–v10.
    var requiresDynamicCaptionFormat: Bool {
        assets.contains { $0.captionCues?.contains { $0.dynamic != nil } == true }
    }

    /// A v2 asset not on the timeline must not silently change the legacy
    /// burn style of an unrelated visible caption.
    var hasProjectedDynamicCaptions: Bool {
        // This is a query on a possibly unvalidated project; avoid a
        // Dictionary duplicate-key precondition trap.
        let assets = Dictionary(self.assets.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        return clips.contains { clip in
            guard let map = clip.timeMap else { return false }
            return assets[clip.assetID]?.captionCues?.contains { cue in
                guard let payload = cue.dynamic, let end = try? cue.checkedEndTicks() else { return false }
                let left = max(cue.startTicks, map.sourceStart), right = min(end, map.sourceEnd)
                guard left < right else { return false }
                // A source-intersecting group must still select dynamic burn
                // even if its projection collapses; burn-in refuses that loss.
                return !payload.groups(intersecting: left..<right).isEmpty
            } ?? false
        }
    }

    func validateDynamicCaptionObservations() throws {
        for asset in assets { try CaptionCue.validateObservationBounds(asset.captionCues ?? [], assetDuration: asset.durationTicks) }
    }
}
