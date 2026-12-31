// SPDX-License-Identifier: MIT
import Foundation

/// A read-only edit check. No decoding, file access or analysis of pixels.
/// All positions are half-open, on the project's 600 Hz clock.
public struct TimelineReview: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case noPicture, shortShot, repeatedVideo
    }

    public enum Issue: Error, Equatable, Sendable {
        case invalidIndex, invalidThreshold, reportTooLarge
    }

    public struct Location: Sendable, Equatable {
        public let span: Range<Int64>
        public let clipID: UUID?
        public let track: Int?
        /// False only for a source overlap skipped in its entirety by retiming.
        /// In that case span locates the clip, never a fabricated sample.
        public let hasSourceSamples: Bool

        public var gridPositions: Int64 {
            let step = TimelineNavigationPlan.stepTicks
            func ceilStep(_ tick: Int64) -> Int64 { tick / step + (tick % step == 0 ? 0 : 1) }
            return ceilStep(span.upperBound) - ceilStep(span.lowerBound)
        }

        fileprivate init(_ span: Range<Int64>, clip: Clip? = nil, sampled: Bool = true) {
            self.span = span
            clipID = clip?.id
            track = clip?.track
            hasSourceSamples = sampled
        }

        /// Publish the new IN and OUT together. A failed validation leaves
        /// both prior marks and the primary/multiple selection untouched.
        public func mark(in session: inout TimelineEditSession) throws {
            guard hasSourceSamples, span.lowerBound >= 0, span.upperBound <= session.duration,
                  !span.isEmpty else { throw TimelineError.invalidRange }
            var next = session
            next.clearRange()
            try next.markIn(at: span.lowerBound)
            try next.markOut(at: span.upperBound)
            session = next
        }
    }

    public struct Finding: Sendable, Equatable, Identifiable {
        public struct ID: Hashable, Sendable {
            fileprivate let kind: Kind
            fileprivate let start: Int64
            fileprivate let clip: UUID?
            fileprivate let other: UUID?
        }
        public var id: ID {
            ID(kind: kind, start: primary.span.lowerBound, clip: primary.clipID, other: other?.clipID)
        }
        public let kind: Kind
        public let primary: Location
        public let other: Location?
        public let sharedSource: Range<Int64>?

        public func intersects(_ range: TimelineRange) -> Bool {
            let window = range.startTick..<range.endTick
            return window.overlaps(primary.span) || other?.span.overlaps(window) == true
        }
    }

    public let gaps: [Finding]
    public let shortShots: [Finding]
    public let repeats: [Finding]
    public let uncoveredTicks: Int64

    public subscript(_ kind: Kind) -> [Finding] {
        switch kind {
        case .noPicture: gaps
        case .shortShot: shortShots
        case .repeatedVideo: repeats
        }
    }

    private typealias Entry = TimelinePresentationIndex.Entry
    private struct Use {
        let entry: Entry
        let map: ClipTimeMap
        let order: Int

        func location(_ common: Range<Int64>) -> Location {
            let sampled = TimelineReview.sampledTicks(in: common, map: map)
            return Location(sampled ?? entry.range, clip: entry.clip, sampled: sampled != nil)
        }
    }

    /// The caller supplies the same validated snapshot as the mounted timeline.
    /// No pixel-derived conclusions can follow from the presence of a picture clip.
    public init(index: TimelinePresentationIndex, shortSteps: Int = 2) throws {
        guard (1...30).contains(shortSteps) else { throw Issue.invalidThreshold }
        try Task.checkCancellation()
        var pictures: [Entry] = []
        for lane in index.lanes {
            for entry in lane.entries {
                try Task.checkCancellation()
                guard let asset = index.assets[entry.clip.assetID] else { throw Issue.invalidIndex }
                if asset.kind != .audio { pictures.append(entry) }
            }
        }
        pictures.sort {
            if $0.range.lowerBound != $1.range.lowerBound { return $0.range.lowerBound < $1.range.lowerBound }
            if $0.clip.track != $1.clip.track { return $0.clip.track < $1.clip.track }
            return $0.id.uuidString < $1.id.uuidString
        }
        var groups: [UUID: [Use]] = [:]
        var holes: [Finding] = []
        var short: [Finding] = []
        var cursor: Int64 = 0
        var missing: Int64 = 0
        func gap(to end: Int64) {
            guard cursor < end else { return }
            missing += end - cursor
            holes.append(Finding(kind: .noPicture, primary: Location(cursor..<end), other: nil, sharedSource: nil))
        }
        let threshold = Int64(shortSteps) * TimelineNavigationPlan.stepTicks
        for (order, item) in pictures.enumerated() {
            try Task.checkCancellation()
            gap(to: item.range.lowerBound)
            cursor = max(cursor, item.range.upperBound)
            if item.range.upperBound - item.range.lowerBound <= threshold {
                short.append(Finding(kind: .shortShot, primary: Location(item.range, clip: item.clip),
                                     other: nil, sharedSource: nil))
            }
            guard let asset = index.assets[item.clip.assetID], asset.kind == .video else { continue }
            guard let map = item.clip.timeMap, map.sourceEnd <= asset.durationTicks else { throw Issue.invalidIndex }
            groups[asset.id, default: []].append(Use(entry: item, map: map, order: order))
        }
        gap(to: index.duration)
        self.gaps = holes
        self.uncoveredTicks = missing
        self.shortShots = short

        // Source-order sweep, one witness per overlapping insertion. The prior
        // use with the farthest end intersects whenever any prior use does.
        // Repeating a whole reel n times costs n-1 findings, not n² pairs.
        var matches: [(order: Int, partner: Int, finding: Finding)] = []
        for group in groups.values where group.count > 1 {
            try Task.checkCancellation()
            let sorted = group.sorted {
                if $0.map.sourceStart != $1.map.sourceStart { return $0.map.sourceStart < $1.map.sourceStart }
                if $0.map.sourceEnd != $1.map.sourceEnd { return $0.map.sourceEnd > $1.map.sourceEnd }
                return $0.order < $1.order
            }
            guard var farthest = sorted.first else { continue }
            for item in sorted.dropFirst() {
                try Task.checkCancellation()
                if item.map.sourceStart < farthest.map.sourceEnd {
                    let span = item.map.sourceStart..<min(item.map.sourceEnd, farthest.map.sourceEnd)
                    let (a, b) = item.order > farthest.order ? (item, farthest) : (farthest, item)
                    let finding = Finding(kind: .repeatedVideo, primary: a.location(span),
                                          other: b.location(span), sharedSource: span)
                    matches.append((a.order, b.order, finding))
                }
                if item.map.sourceEnd > farthest.map.sourceEnd { farthest = item }
            }
        }
        matches.sort { lhs, rhs in
            let a = lhs.finding.primary.span.lowerBound, b = rhs.finding.primary.span.lowerBound
            if a != b { return a < b }
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.partner < rhs.partner
        }
        try Task.checkCancellation()
        self.repeats = matches.map(\.finding)
    }

    /// Find exactly the timeline ticks whose source samples lie inside the
    /// requested source interval. A rounded edit boundary is not a sample.
    static func sampledTicks(in span: Range<Int64>, map: ClipTimeMap) -> Range<Int64>? {
        guard !span.isEmpty, span.lowerBound < map.sourceEnd, map.sourceStart < span.upperBound else { return nil }
        if span.lowerBound <= map.sourceStart, map.sourceEnd <= span.upperBound {
            return map.timelineStart..<map.timelineEnd
        }
        func crossing(_ boundary: Int64) -> Int64 {
            var low = map.timelineStart, high = map.timelineEnd
            while low < high {
                let mid = low + (high - low) / 2
                guard let sample = map.sourceSample(atTimelineTick: mid) else { return map.timelineEnd }
                if map.reversed ? sample < boundary : sample >= boundary { high = mid }
                else { low = mid + 1 }
            }
            return low
        }
        let a = crossing(map.reversed ? span.upperBound : span.lowerBound)
        let b = crossing(map.reversed ? span.lowerBound : span.upperBound)
        return a < b ? a..<b : nil
    }
}

// The report is intentionally data-only. Every textual cell is a fixed token
// or a clock value. Filenames, paths, draft IDs and marker notes stay private.
public extension TimelineReview {
    static let maximumReportBytes = 16 * 1_024 * 1_024

    func findings(_ kind: Kind, touching range: TimelineRange?) -> [Finding] {
        guard let range else { return self[kind] }
        return self[kind].filter { $0.intersects(range) }
    }

    /// The scope is an intersection filter. Keep complete intervals and the
    /// other side of a reuse pair so a reviewer can navigate both locations.
    func csv(touching range: TimelineRange? = nil) throws -> Data {
        try Task.checkCancellation()
        var bytes = Data()
        let header = [
            "check", "track", "start_tick_600", "end_exclusive_tick_600", "start_tc30", "end_exclusive_tc30",
            "grid_positions", "location", "other_track", "other_start_tick_600", "other_end_exclusive_tick_600",
            "other_location", "shared_source_start_tick_600", "shared_source_end_exclusive_tick_600"
        ]
        func row(_ fields: [String]) throws {
            let line = fields.joined(separator: ",") + "\r\n"
            guard line.utf8.count <= Self.maximumReportBytes - bytes.count else { throw Issue.reportTooLarge }
            bytes.append(contentsOf: line.utf8)
        }
        try row(header)
        for kind in Kind.allCases {
            for item in self[kind] {
                try Task.checkCancellation()
                if let range, !item.intersects(range) { continue }
                let location = item.primary
                let other = item.other
                let wholeClip = "clip_without_sample"
                let values: [String] = [
                    kind.rawValue, location.track.map(String.init) ?? "",
                    String(location.span.lowerBound), String(location.span.upperBound),
                    TimelineTimecode.format(location.span.lowerBound), TimelineTimecode.format(location.span.upperBound),
                    String(location.gridPositions), location.hasSourceSamples ? "interval" : wholeClip,
                    other?.track.map(String.init) ?? "",
                    other.map { String($0.span.lowerBound) } ?? "", other.map { String($0.span.upperBound) } ?? "",
                    other.map { $0.hasSourceSamples ? "interval" : wholeClip } ?? "",
                    item.sharedSource.map { String($0.lowerBound) } ?? "",
                    item.sharedSource.map { String($0.upperBound) } ?? ""
                ]
                try row(values)
            }
        }
        return bytes
    }
}
