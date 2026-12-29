// SPDX-License-Identifier: MIT
import Foundation

/// Scalar copy of one final, local recognizer segment. The recognizer may
/// report more than one word in a segment; confidence is about recognition,
/// not a bound on the timestamp error. No word subdivision is inferred.
public struct DirectorSpeechSample: Equatable, Sendable {
    public let timestamp: Double
    public let duration: Double
    public let text: String
    public let recognitionConfidence: Double?

    public init(timestamp: Double, duration: Double, text: String, recognitionConfidence: Double?) {
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
        self.recognitionConfidence = recognitionConfidence
    }
}

public struct DirectorSpeechSegment: Equatable, Sendable {
    public let range: DirectorRange
    public let text: String
    public let recognitionConfidence: Double?
    public let truncatedAtCaptureEnd: Bool
    /// Original recognizer report, relative to the admitted capture. The
    /// source range above is the outward-rounded, capture-clipped interval.
    public let reportedTimestampSeconds: Double
    public let reportedDurationSeconds: Double
}

/// Ephemeral evidence of final recognition segments, not a persisted caption
/// edit, a complete speech detector, or an exact per-word timing claim.
public struct DirectorSpeechEvidence: Equatable, Sendable {
    public static let maximumCaptureTicks = Int64(Project.timescale) * 60
    public static let maximumSegments = 4096
    public static let maximumTextBytes = 128 * 1024
    public let scope: DirectorScope
    public let capture: DirectorRange
    public let localeIdentifier: String?
    public let segments: [DirectorSpeechSegment]
    /// No segment observation here; does not imply silence or no speech.
    public let unknown: [DirectorRange]
    private let captionWords: [CaptionWord]

    public init?(scope: DirectorScope, capture: DirectorRange, samples: [DirectorSpeechSample], localeIdentifier: String? = nil) {
        guard scope.range.contains(capture), capture.duration <= Self.maximumCaptureTicks,
              samples.count <= Self.maximumSegments,
              localeIdentifier.map({ !$0.isEmpty && $0.utf8.count <= 128 }) ?? true else { return nil }
        let clock = Double(Project.timescale)
        // Same integer-jitter convention as CaptionTimeline. Outside a
        // negligible fraction of one tick, round protection outwards.
        func tick(_ seconds: Double, _ rounding: FloatingPointRoundingRule) -> Int64? {
            let value = seconds * clock
            guard value.isFinite, value >= 0 else { return nil }
            let nearest = value.rounded()
            return Int64(exactly: abs(value - nearest) < 1e-7 ? nearest : value.rounded(rounding))
        }
        var totalBytes = 0
        var rows: [(Int, DirectorSpeechSegment)] = []
        rows.reserveCapacity(samples.count)
        for (index, sample) in samples.enumerated() {
            let endSeconds = sample.timestamp + sample.duration
            let count = sample.text.utf8.count
            guard count > 0, count <= CaptionCue.maximumTextUTF8Bytes,
                  totalBytes <= Self.maximumTextBytes - count else { return nil }
            let text = String(sample.text.unicodeScalars.map { scalar in
                scalar.value < 32 || (127...159).contains(scalar.value) ? " " : String(scalar)
            }.joined())
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  sample.timestamp.isFinite, sample.timestamp >= 0,
                  sample.duration.isFinite, sample.duration > 0,
                  sample.duration <= Double(Self.maximumCaptureTicks) / clock + 1,
                  endSeconds.isFinite, endSeconds > sample.timestamp,
                  let lo = tick(sample.timestamp, .down),
                  lo >= 0, lo < capture.duration,
                  let hi = tick(endSeconds, .up), hi > lo,
                  sample.recognitionConfidence.map({ $0.isFinite && (0...1).contains($0) }) ?? true,
                  let range = DirectorRange(start: capture.start + lo,
                                            end: capture.start + min(hi, capture.duration))
            else { return nil }
            totalBytes += count
            rows.append((index, .init(range: range, text: text,
                recognitionConfidence: sample.recognitionConfidence,
                truncatedAtCaptureEnd: hi > capture.duration,
                reportedTimestampSeconds: sample.timestamp, reportedDurationSeconds: sample.duration)))
        }
        // Preserve the supplied text and order at equal starts, without
        // synthesizing missing intervals or moving reported segment times.
        let segments = rows.sorted {
            $0.1.range.start == $1.1.range.start ? $0.0 < $1.0 : $0.1.range.start < $1.1.range.start
        }.map(\.1)
        var unknown: [DirectorRange] = []
        var cursor = scope.range.start
        for segment in segments {
            if let gap = DirectorRange(start: cursor, end: segment.range.start) { unknown.append(gap) }
            cursor = max(cursor, segment.range.end)
        }
        if let tail = DirectorRange(start: cursor, end: scope.range.end) { unknown.append(tail) }
        self.scope = scope
        self.capture = capture
        self.localeIdentifier = localeIdentifier
        self.segments = segments
        self.unknown = unknown
        self.captionWords = samples.map { CaptionWord(timestamp: $0.timestamp, duration: $0.duration, text: $0.text) }
    }

    /// Display-page grouping is deliberately independent of the protected raw
    /// intervals. Existing caption metadata, including explicitly deleted
    /// captions ([]), takes precedence over an uncommitted ASR proposal.
    public func suggestedCaptions(existing: [CaptionCue]?) -> [CaptionCue] {
        if let existing { return existing }
        // The existing caption grouper receives the actual reported times,
        // never the already outward-rounded protection intervals. Otherwise
        // a binary floating-point boundary can expand a display cue twice.
        return CaptionTimeline.cues(words: captionWords, sourceStartTicks: capture.start,
                                    sourceDurationTicks: capture.duration)
    }
}

/// Ephemeral proof that these exact stored cues were explicitly proposed
/// from the same raw recognition. It can only be made by a reviewed caption
/// draft after preparing its matching project value, never from arbitrary
/// stored metadata. The host still checks source bytes and project epoch.
public struct DirectorSpeechCaptionBinding: Equatable, Sendable {
    fileprivate let evidence: DirectorSpeechEvidence
    fileprivate let cues: [CaptionCue]

    func matching(scope: DirectorScope, captions: [CaptionCue]?) -> DirectorSpeechEvidence? {
        guard scope == evidence.scope, captions == cues, !cues.isEmpty else { return nil }
        return evidence
    }
}

/// Stable, uncommitted display-caption proposal. It is separate from ASR
/// timing and cannot modify source media or existing caption metadata.
public struct DirectorSpeechCaptionDraft: Equatable, Sendable {
    public let scope: DirectorScope
    public let capture: DirectorRange
    public let asset: MediaAsset
    public let clip: Clip
    public private(set) var cues: [CaptionCue]
    private let evidence: DirectorSpeechEvidence

    public init?(evidence: DirectorSpeechEvidence, asset: MediaAsset, clip: Clip) {
        guard asset.captionCues == nil, DirectorScope(asset: asset, clip: clip) == evidence.scope else { return nil }
        let proposed = evidence.suggestedCaptions(existing: nil)
        var seen = Set<UUID>()
        guard !proposed.isEmpty,
              (try? CaptionCue.validate(proposed, start: evidence.capture.start, end: evidence.capture.end, seen: &seen)) != nil
        else { return nil }
        self.scope = evidence.scope
        self.capture = evidence.capture
        self.asset = asset
        self.clip = clip
        self.cues = proposed
        self.evidence = evidence
    }

    /// Text edits do not reinterpret timing. An invalid edit is refused
    /// without partially changing the proposal or its cue identifiers.
    public mutating func replaceText(cueID: UUID, with text: String) throws {
        guard let index = cues.firstIndex(where: { $0.id == cueID }) else { throw DirectorError.staleSource }
        var candidate = cues
        candidate[index].text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<UUID>()
        try CaptionCue.validate(candidate, start: capture.start, end: capture.end, seen: &seen)
        cues = candidate
    }

    /// Explicit one-value transaction for the host's undo stack. The host
    /// must also revalidate the real file key; this pure check prevents
    /// overwriting captions (including an empty edited list) in a stale plan.
    /// Only bind the exact resulting metadata (including edited wording and
    /// cue IDs). A delete, unrelated edit or altered timing invalidates this
    /// binding; it cannot reintroduce removed captions.
    public func confirmedBinding(in candidate: Project) -> DirectorSpeechCaptionBinding? {
        var expected = asset
        expected.captionCues = cues
        guard candidate.assets.first(where: { $0.id == asset.id }) == expected,
              candidate.clips.first(where: { $0.id == clip.id }) == clip else { return nil }
        return .init(evidence: evidence, cues: cues)
    }

    public func applying(to project: Project) throws -> Project {
        guard project.assets.first(where: { $0.id == asset.id }) == asset,
              project.clips.first(where: { $0.id == clip.id }) == clip else { throw DirectorError.staleSource }
        var candidate = project
        try candidate.replaceCaptions(assetID: asset.id, sourceStartTicks: capture.start,
                                      sourceDurationTicks: capture.duration, with: cues)
        return candidate
    }
}
