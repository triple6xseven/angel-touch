// SPDX-License-Identifier: MIT
import Foundation

public enum TimelineTranscriptSearchError: Error, Equatable, Sendable, LocalizedError {
    case budgetExceeded, queryTooLong, invalidPageSize, staleCursor

    public var errorDescription: String? {
        switch self {
        case .budgetExceeded: return "The timeline transcript exceeds the bounded search budget."
        case .queryTooLong: return "The search phrase is too long."
        case .invalidPageSize: return "The search page size is outside its supported range."
        case .staleCursor: return "The transcript or search phrase changed. Search again."
        }
    }
}

/// Find an existing caption group in the assembled timeline, without starting
/// another recognition job. A hit is an editorial cue interval, not a timed
/// speech word: trimmed cue fragments may retain the original group's text.
public struct TimelineTranscriptSearch: Sendable {
    public static let maximumCues = 10_000
    public static let maximumTextBytes = 8 * 1024 * 1024
    public static let maximumAssets = 512
    public static let maximumClips = 16_384
    public static let maximumSourceCues = 32_768
    public static let maximumSourceIntersections = 65_536
    public static let maximumSourceTextBytes = 16 * 1024 * 1024
    public static let maximumQueryBytes = 512
    public static let maximumPageSize = 128

    public struct Hit: Equatable, Sendable {
        public let ordinal: Int
        public let cue: TimelineCaption
    }
    public struct Cursor: Equatable, Sendable {
        fileprivate let snapshot: UUID
        fileprivate let query: String
        fileprivate let nextOrdinal: Int
    }
    public struct Page: Equatable, Sendable {
        public let hits: [Hit]
        public let next: Cursor?
    }

    private let snapshot = UUID()
    private let cues: [TimelineCaption]
    private let normalized: [String]
    public var cueCount: Int { cues.count }

    /// One immutable snapshot: the same sorted half-open intervals already
    /// used by caption preview and export. Rebuild on timeline/transcript
    /// revision; the host must verify its current project before seeking.
    public init(project: Project) throws {
        try Task.checkCancellation()
        // Bound preprocessing BEFORE Project.validate / projection sorts and
        // traverses the graph. The retained index cap alone did not constrain
        // a huge caption-free project or unused source transcripts.
        guard project.assets.count<=Self.maximumAssets,project.clips.count<=Self.maximumClips else {
            throw TimelineTranscriptSearchError.budgetExceeded
        }
        var sourceCount=0,sourceBytes=0
        for asset in project.assets {
            try Task.checkCancellation()
            guard let source=asset.captionCues else{continue}
            guard source.count<=Self.maximumSourceCues-sourceCount else{throw TimelineTranscriptSearchError.budgetExceeded}
            sourceCount+=source.count
            for cue in source {
                try Task.checkCancellation()
                let size=cue.text.utf8.count
                guard size<=Self.maximumSourceTextBytes-sourceBytes else{throw TimelineTranscriptSearchError.budgetExceeded}
                sourceBytes+=size
            }
        }
        // Each overlapping source interval costs work even when its projected
        // duration collapses to zero. Count before calling the canonical mapper.
        try project.validate()
        try Self.checkIntersectionBudget(project)
        let projected: [TimelineCaption]
        do { projected=try CaptionTimeline.projected(project:project,limit:Self.maximumCues) }
        catch CaptionTimelineError.tooManyCaptions { throw TimelineTranscriptSearchError.budgetExceeded }
        try Task.checkCancellation()
        var text: [String]=[];text.reserveCapacity(projected.count)
        var bytes=0
        for cue in projected {
            try Task.checkCancellation()
            let value=Self.normalize(cue.text)
            bytes += cue.text.utf8.count + value.utf8.count
            guard bytes<=Self.maximumTextBytes else {throw TimelineTranscriptSearchError.budgetExceeded}
            text.append(value)
        }
        self.cues=projected;self.normalized=text
    }

    /// Case/diacritic/width-insensitive substring matching within a cue.
    /// A wrapped line is ordinary whitespace, never a new inferred word time.
    /// Pages are bound to their exact source snapshot and normalized query.
    public func search(_ phrase: String, after cursor: Cursor? = nil, limit: Int = 24) throws -> Page {
        try Task.checkCancellation()
        guard (1...Self.maximumPageSize).contains(limit) else {throw TimelineTranscriptSearchError.invalidPageSize}
        guard phrase.utf8.count<=Self.maximumQueryBytes else{throw TimelineTranscriptSearchError.queryTooLong}
        let query=Self.normalize(phrase)
        guard query.utf8.count<=Self.maximumQueryBytes else{throw TimelineTranscriptSearchError.queryTooLong}
        if let cursor, cursor.snapshot != snapshot || cursor.query != query {throw TimelineTranscriptSearchError.staleCursor}
        guard !query.isEmpty else {return Page(hits:[],next:nil)}
        let start=cursor?.nextOrdinal ?? 0
        guard start>=0,start<=normalized.count else{throw TimelineTranscriptSearchError.staleCursor}
        var hits:[Hit]=[];hits.reserveCapacity(limit)
        for i in start..<normalized.count {
            if i%128==0 {try Task.checkCancellation()}
            guard normalized[i].contains(query) else{continue}
            if hits.count==limit {
                try Task.checkCancellation()
                return Page(hits:hits,next:.init(snapshot:snapshot,query:query,nextOrdinal:i))
            }
            hits.append(.init(ordinal:i,cue:cues[i]))
        }
        try Task.checkCancellation()
        return Page(hits:hits,next:nil)
    }

    private static func checkIntersectionBudget(_ project: Project) throws {
        var catalog: [UUID: [CaptionCue]] = [:]
        for asset in project.assets { catalog[asset.id] = asset.captionCues }
        func lowerBound(_ cues: [CaptionCue], _ tick: Int64) -> Int {
            var low = 0, high = cues.count
            while low < high {
                let mid = low + (high - low) / 2
                if cues[mid].startTicks < tick { low = mid + 1 } else { high = mid }
            }
            return low
        }
        var remaining = maximumSourceIntersections
        for clip in project.clips {
            try Task.checkCancellation()
            guard let cues = catalog[clip.assetID], !cues.isEmpty, let map = clip.timeMap else { continue }
            let first = lowerBound(cues, map.sourceStart)
            let end = lowerBound(cues, map.sourceEnd)
            var count = end - first
            if first > 0, try cues[first - 1].checkedEndTicks() > map.sourceStart { count += 1 }
            guard count <= remaining else { throw TimelineTranscriptSearchError.budgetExceeded }
            remaining -= count
        }
    }

    private static func normalize(_ value:String)->String {
        let folded=value.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:Locale(identifier:"en_US_POSIX"))
        return folded.split(whereSeparator:{$0.isWhitespace}).joined(separator:" ")
    }
}
