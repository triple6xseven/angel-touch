// SPDX-License-Identifier: MIT
import Foundation

/// One recognition segment. Its times are relative to the transcribed source
/// range, not to the underlying file or edited project position.
public struct CaptionWord: Equatable, Sendable {
    public let timestamp: Double
    public let duration: Double
    public let text: String

    public init(timestamp: Double, duration: Double, text: String) {
        self.timestamp = timestamp
        self.duration = duration
        self.text = text
    }
}

/// One asset caption projected through one forward clip into project time.
public struct TimelineCaption: Equatable, Sendable {
    public let startTicks: Int64
    public let durationTicks: Int64
    public let text: String
    public let track: Int

    public init(startTicks: Int64, durationTicks: Int64, text: String, track: Int = 0) {
        self.startTicks = startTicks
        self.durationTicks = durationTicks
        self.text = text
        self.track = track
    }
}

public enum CaptionTimelineError: Error, Equatable, Sendable, LocalizedError {
    case reversedCaption, invalidRange, tooManyCaptions, invalidCaptionText, srtTimeLimit

    public var errorDescription: String? {
        switch self {
        case .reversedCaption: return "Captions on a reversed source interval are not supported. Use forward playback for that clip."
        case .invalidRange: return "A caption interval cannot be represented on this timeline."
        case .tooManyCaptions: return "This montage contains too many caption intervals to export at once."
        case .invalidCaptionText: return "A caption has no safe text to export. Please edit the text first."
        case .srtTimeLimit: return "SRT export supports caption timestamps below 100 hours."
        }
    }
}

/// Local caption grouping, projection and sidecar serialization. Recognition
/// itself lives in a platform adapter; no media or network access occurs here.
public enum CaptionTimeline {
    private static let maximumCueCount = CaptionCue.maximumCountPerAsset
    private static let maximumTextBytes = CaptionCue.maximumTextUTF8Bytes
    private static let maximumSRTBytes = 32 * 1024 * 1024
    private static let maximumProjectedCount = 100_000
    private static let maximumGap = Int64(Project.timescale) * 3 / 5
    private static let maximumCueDuration = Int64(Project.timescale) * 3
    private static let lineLength = 42

    private struct TimedText {
        let start: Int64
        let end: Int64
        let text: String
    }

    /// Group valid recognition segments into source-absolute captions. Invalid
    /// words are ignored, the end of the last word is clipped to the selected
    /// source range, and words are kept in chronological/recognizer order.
    /// Target two lines of approximately 42 characters each, split at gaps
    /// >0.6s or a 3s span. A lone long word/overlap may require extra lines;
    /// long timing intervals are split into consecutive <=3s cues rather than
    /// discarding their ending. Overlapping groups are combined only for the
    /// overlapping period, preserving all recognized text and source time.
    /// Bound to 4,096 cues and 1,024 UTF-8 bytes per cue; return [] if a result
    /// cannot safely fit the model. Text/timing grouping is deterministic; cue
    /// IDs are fresh so equal utterances on different assets do not collide.
    public static func cues(words: [CaptionWord], sourceStartTicks: Int64,
                            sourceDurationTicks: Int64) -> [CaptionCue] {
        guard sourceStartTicks >= 0, sourceDurationTicks > 0,
              !sourceStartTicks.addingReportingOverflow(sourceDurationTicks).overflow,
              words.count <= maximumCueCount * 32 else { return [] }
        let timed = words.enumerated().compactMap { index, word -> (Int, TimedText)? in
            guard word.timestamp.isFinite, word.timestamp >= 0,
                  word.duration.isFinite, word.duration > 0,
                  (word.timestamp + word.duration).isFinite,
                  word.timestamp + word.duration > word.timestamp,
                  let start = ticks(word.timestamp, rounding: .down), start < sourceDurationTicks,
                  let rawEnd = ticks(word.timestamp + word.duration, rounding: .up),
                  word.text.utf8.count <= maximumTextBytes * 4 else { return nil }
            let end = min(sourceDurationTicks, rawEnd)
            let text = plainWords(word.text)
            guard end > start, !text.isEmpty, text.utf8.count <= maximumTextBytes else { return nil }
            return (index, TimedText(start: start, end: end, text: text))
        }.sorted { lhs, rhs in
            lhs.1.start == rhs.1.start ? lhs.0 < rhs.0 : lhs.1.start < rhs.1.start
        }.map(\.1)

        var groups: [TimedText] = []
        var pending: TimedText?
        func flush() {
            if let value = pending {
                groups.append(.init(start: value.start, end: value.end, text: wrap(value.text)))
            }
            pending = nil
        }
        for word in timed {
            if let current = pending {
                let joined = joinWords(current.text, word.text)
                let end = max(current.end, word.end)
                if word.start - current.end <= maximumGap, end - current.start <= maximumCueDuration,
                   joined.utf8.count <= maximumTextBytes, wrap(joined).split(separator: "\n").count <= 2 {
                    pending = TimedText(start: current.start, end: end, text: joined)
                } else {
                    flush()
                    pending = word
                }
            } else {
                pending = word
            }
        }
        flush()
        guard let flattened = try? flatten(groups, limit: maximumCueCount, perTextLimit: maximumTextBytes, totalTextLimit: maximumCueCount * maximumTextBytes) else { return [] }
        var result: [CaptionCue] = []
        for group in flattened {
            guard group.text.utf8.count <= maximumTextBytes else { return [] }
            var start = group.start
            while start < group.end {
                guard result.count < maximumCueCount else { return [] }
                let span = min(maximumCueDuration, group.end - start)
                result.append(CaptionCue(startTicks: sourceStartTicks + start, durationTicks: span, text: group.text))
                start += span
            }
        }
        return result
    }

    /// Intersect each source caption with every clip independently. Split,
    /// trim, duplicate, move, multi-track overlap and undo use this same mapping.
    /// Captioned reversed intervals have no agreed reading order and throw;
    /// a reverse clip with no intersecting caption contributes no text.
    public static func projected(project: Project) throws -> [TimelineCaption] {
        try projected(project: project, limit: maximumProjectedCount)
    }

    /// The burn-in path uses the identical source intersection with a tighter
    /// preparation budget; preview and SRT keep their original public limit.
    static func projected(project: Project, limit: Int) throws -> [TimelineCaption] {
        try project.validate()
        guard limit >= 0, limit <= maximumProjectedCount else { throw CaptionTimelineError.tooManyCaptions }
        let assets = Dictionary(uniqueKeysWithValues: project.assets.map { ($0.id, $0) })
        var result: [TimelineCaption] = []
        for clip in project.clips {
            guard let captions = assets[clip.assetID]?.captionCues, !captions.isEmpty else { continue }
            guard let map = clip.timeMap else { throw CaptionTimelineError.invalidRange }
            let sourceEnd = map.sourceEnd
            // Source arrays are validated sorted and nonoverlapping by Project.
            // Locate the first possible intersection instead of scanning the
            // whole asset for every short edit of a long recognition result.
            var lo = 0, hi = captions.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let cue = captions[mid]
                let (end, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
                guard !overflow else { throw CaptionTimelineError.invalidRange }
                if end <= clip.sourceStartTicks { lo = mid + 1 } else { hi = mid }
            }
            for i in lo..<captions.count {
                let cue = captions[i]
                if cue.startTicks >= sourceEnd { break }
                let (cueEnd, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
                guard !overflow else { throw CaptionTimelineError.invalidRange }
                let left = max(clip.sourceStartTicks, cue.startTicks)
                let right = min(sourceEnd, cueEnd)
                guard right > left else { continue }
                let intersecting = cue.dynamic?.groups(intersecting: left..<right)
                // A reversed slice wholly inside an inactive dynamic page gap
                // has no caption to render. Actual group overlap (even below
                // one output tick) and legacy cues still refuse reversal.
                guard intersecting?.isEmpty != true else { continue }
                guard !clip.reversed else { throw CaptionTimelineError.reversedCaption }
                guard let range = map.timelineRange(forSourceRange: left..<right) else { continue }
                let text: String
                if let payload = cue.dynamic, let intersecting {
                    // Plain preview/SRT and the dynamic renderer must agree
                    // about which groups survived a trim or Velocity mapping.
                    // Preserve page timing (including an internal quiet gap),
                    // but do not print text from a wholly excluded group.
                    let visible = intersecting.filter {
                        map.timelineRange(forSourceRange: $0.startTicks..<$0.endTicks) != nil
                    }
                    guard !visible.isEmpty else { continue }
                    text = visible.count == payload.groups.count ? cue.text : visible.map(\.text).joined(separator: " ")
                } else { text = cue.text }
                guard result.count < limit else { throw CaptionTimelineError.tooManyCaptions }
                result.append(.init(startTicks: range.lowerBound,
                                    durationTicks: range.upperBound - range.lowerBound,
                                    text: text, track: clip.track))
            }
        }
        return result.sorted(by: chronological)
    }

    /// Preview all simultaneous captions, in ascending track order, with an
    /// exclusive end tick. Never select one track and discard another.
    public static func activeText(at tick: Int64, cues: [TimelineCaption]) -> String {
        guard tick >= 0 else { return "" }
        return cues.filter { cue in
            cue.startTicks >= 0 && cue.durationTicks > 0 && tick >= cue.startTicks && tick - cue.startTicks < cue.durationTicks
        }.sorted(by: displayOrder).map { cleanCaption($0.text) }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// SRT uses nonoverlapping intervals, not competing timestamp records.
    /// At each cross-track start/end boundary the active text is combined in
    /// track order. Adjacent intervals with identical text merge harmlessly;
    /// gaps do not. Ticks are converted to ms by flooring each shared boundary
    /// (600 ticks/s => every nonempty tick interval remains positive). Timestamps
    /// at or above 100 hours throw instead of emitting ambiguous/overflowing SRT.
    public static func srt(project: Project) throws -> String {
        let projected = try projected(project: project).sorted(by: displayOrder)
        let timed = try projected.map { cue -> TimedText in
            let text = srtText(cue.text)
            guard !text.isEmpty else { throw CaptionTimelineError.invalidCaptionText }
            let (end, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
            guard !overflow else { throw CaptionTimelineError.invalidRange }
            return .init(start: cue.startTicks, end: end, text: text)
        }
        let intervals = try flatten(timed, limit: maximumProjectedCount * 2, perTextLimit: maximumSRTBytes, totalTextLimit: maximumSRTBytes)
        var result = ""
        var byteCount = 0
        for (i, interval) in intervals.enumerated() {
            let start = try stamp(interval.start)
            let end = try stamp(interval.end)
            let line = "\(i + 1)\n\(start) --> \(end)\n\(interval.text)\n\n"
            let lineBytes = line.utf8.count
            guard lineBytes <= maximumSRTBytes - byteCount else { throw CaptionTimelineError.tooManyCaptions }
            byteCount += lineBytes
            result += line
        }
        return result
    }

    /// Combined plain caption text on exact half-open project intervals. The
    /// display order, cleaning and sweep are shared with preview/SRT, but no
    /// SRT escape sequences, timing syntax or timestamp rounding enter a movie.
    static func combinedPlainIntervals(from cues: [TimelineCaption], limit: Int,
                                       perTextLimit: Int, totalTextLimit: Int) throws
        -> [(start: Int64, end: Int64, text: String)] {
        let timed = try cues.sorted(by: displayOrder).map { cue -> TimedText in
            let text = cleanCaption(cue.text)
            guard !text.isEmpty else { throw CaptionTimelineError.invalidCaptionText }
            let (end, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
            guard !overflow else { throw CaptionTimelineError.invalidRange }
            return .init(start: cue.startTicks, end: end, text: text)
        }
        let intervals = try flatten(timed, limit: limit,
                                    perTextLimit: perTextLimit, totalTextLimit: totalTextLimit)
        return intervals.map { (start: $0.start, end: $0.end, text: $0.text) }
    }

    // MARK: - Internal timing and text helpers

    private static func ticks(_ seconds: Double, rounding: FloatingPointRoundingRule) -> Int64? {
        let value = seconds * Double(Project.timescale)
        guard value.isFinite, value >= 0 else { return nil }
        // Binary floating point addition in recognition metadata may move an
        // otherwise exact whole tick by a negligible fraction of a tick.
        let nearest = value.rounded()
        return Int64(exactly: abs(value - nearest) < 1e-7 ? nearest : value.rounded(rounding))
    }

    private static func chronological(_ a: TimelineCaption, _ b: TimelineCaption) -> Bool {
        if a.startTicks != b.startTicks { return a.startTicks < b.startTicks }
        return displayOrder(a, b)
    }

    private static func displayOrder(_ a: TimelineCaption, _ b: TimelineCaption) -> Bool {
        if a.track != b.track { return a.track < b.track }
        if a.startTicks != b.startTicks { return a.startTicks < b.startTicks }
        if a.durationTicks != b.durationTicks { return a.durationTicks < b.durationTicks }
        return a.text < b.text
    }

    private struct Boundary {
        let tick: Int64
        let index: Int
        let begins: Bool
    }

    /// `values` order is display order, so an active set sorted by index is
    /// deterministic even when input clips begin at the same timestamp.
    private static func flatten(_ values: [TimedText], limit: Int, perTextLimit: Int, totalTextLimit: Int) throws -> [TimedText] {
        var edges: [Boundary] = []
        edges.reserveCapacity(values.count * 2)
        for (i, value) in values.enumerated() {
            guard value.start >= 0, value.end > value.start else { throw CaptionTimelineError.invalidRange }
            edges.append(.init(tick: value.start, index: i, begins: true))
            edges.append(.init(tick: value.end, index: i, begins: false))
        }
        edges.sort {
            if $0.tick != $1.tick { return $0.tick < $1.tick }
            if $0.begins != $1.begins { return !$0.begins } // ending first at a shared boundary
            return $0.index < $1.index
        }
        var active = Set<Int>()
        var result: [TimedText] = []
        var totalTextBytes = 0
        var cursor = edges.first?.tick ?? 0
        var i = 0
        while i < edges.count {
            let tick = edges[i].tick
            if tick > cursor, !active.isEmpty {
                var text = ""
                var textBytes = 0
                for index in active.sorted() {
                    let value = values[index].text
                    let extra = value.utf8.count + (text.isEmpty ? 0 : 1)
                    guard extra <= perTextLimit - textBytes else { throw CaptionTimelineError.tooManyCaptions }
                    if !text.isEmpty { text += "\n" }
                    text += value
                    textBytes += extra
                }
                if let last = result.last, last.end == cursor, last.text == text {
                    result[result.count - 1] = .init(start: last.start, end: tick, text: text)
                } else {
                    guard result.count < limit, textBytes <= totalTextLimit - totalTextBytes else {
                        throw CaptionTimelineError.tooManyCaptions
                    }
                    totalTextBytes += textBytes
                    result.append(.init(start: cursor, end: tick, text: text))
                }
            }
            while i < edges.count, edges[i].tick == tick {
                let edge = edges[i]
                if edge.begins { active.insert(edge.index) } else { active.remove(edge.index) }
                i += 1
            }
            cursor = tick
        }
        return result
    }

    private static func plainWords(_ value: String) -> String {
        // Preserve Unicode grapheme content (including combining marks and
        // emoji joiners); strip structural C0/C1 controls by turning them into
        // spaces before collapsing whitespace.
        let clean = String(value.unicodeScalars.map { scalar in
            scalar.value < 32 || (127...159).contains(scalar.value) ? " " : String(scalar)
        }.joined())
        return clean.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func cleanCaption(_ value: String) -> String {
        value.split(whereSeparator: { $0.isNewline }).map { plainWords(String($0)) }
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func srtText(_ value: String) -> String {
        // Text may contain embedded numbers, timestamps or markup. Keep lines,
        // never blank separators or a literal timing-arrow token in cue text;
        // escape XML-style tags and ampersands rather than injecting markup.
        cleanCaption(value).replacingOccurrences(of: "-->", with: "→")
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func joinWords(_ left: String, _ right: String) -> String {
        let closing = ",.;:!?…)]}"
        let opening = "([{"
        let glue = (right.first.map { closing.contains($0) } ?? false)
            || (left.last.map { opening.contains($0) } ?? false)
        return left + (glue ? "" : " ") + right
    }

    private static func wrap(_ text: String) -> String {
        var lines: [String] = []
        var row = ""
        for word in text.split(separator: " ") {
            var tail = word
            if !row.isEmpty, row.count + 1 + tail.count <= lineLength {
                row += " " + String(tail)
                continue
            }
            if !row.isEmpty { lines.append(row); row = "" }
            // Very long indivisible recognition tokens are not dropped.
            while tail.count > lineLength {
                lines.append(String(tail.prefix(lineLength)))
                tail = tail.dropFirst(lineLength)
            }
            row = String(tail)
        }
        if !row.isEmpty { lines.append(row) }
        return lines.joined(separator: "\n")
    }

    private static func stamp(_ tick: Int64) throws -> String {
        guard tick >= 0 else { throw CaptionTimelineError.invalidRange }
        let scale = Int64(Project.timescale)
        let seconds = tick / scale
        let milliseconds = (tick % scale) * 1_000 / scale
        let hours = seconds / 3_600
        guard hours < 100 else { throw CaptionTimelineError.srtTimeLimit }
        func padded(_ number: Int64, width: Int) -> String {
            let digits = String(number)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(padded(hours, width: 2)):\(padded((seconds / 60) % 60, width: 2)):\(padded(seconds % 60, width: 2)),\(padded(milliseconds, width: 3))"
    }
}
