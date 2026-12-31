// SPDX-License-Identifier: MIT
import Foundation

/// A read-only view of the project's validated, non-overlapping lanes.
/// Retains tick intervals, never geometry that can go stale on resize.
public struct TimelinePresentationIndex: Sendable {
    public struct Entry: Identifiable, Sendable {
        public let clip: Clip
        public let range: Range<Int64>
        public let adjustments:[ClipAdjustment]
        public var id: UUID { clip.id }
    }

    public struct Gap: Identifiable, Sendable {
        public let range: Range<Int64>
        public var id: Int64 { range.lowerBound }
    }

    public struct Lane: Identifiable, Sendable {
        public let track: Int
        public let entries: [Entry]
        public let gaps: [Gap]
        public let kinds: Set<String>
        public var id: Int { track }

        public func entries(in range: Range<Int64>) -> ArraySlice<Entry> {
            Self.visible(entries, in: range, by: \.range)
        }

        public func gaps(in range: Range<Int64>) -> ArraySlice<Gap> {
            Self.visible(gaps, in: range, by: \.range)
        }

        private static func visible<T>(_ items: [T], in window: Range<Int64>,
                                       by range: KeyPath<T, Range<Int64>>) -> ArraySlice<T> {
            guard !window.isEmpty else { return [] }
            let left = items.firstIndexWhereOrdered { $0[keyPath: range].upperBound > window.lowerBound }
            let right = items.firstIndexWhereOrdered { $0[keyPath: range].lowerBound >= window.upperBound }
            return items[left..<max(left, right)]
        }
    }

    public let lanes: [Lane]
    public let assets: [UUID: MediaAsset]
    public let cuts: [Int64]
    public let duration: Int64
    private let byID: [UUID: Entry]

    public init(_ project: Project) {
        let media = Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var grouped: [Int: [Entry]] = [:]
        var lookup: [UUID: Entry] = [:]
        var boundaries: [Int64] = []
        boundaries.reserveCapacity(project.clips.count * 2)
        var length: Int64 = 0
        var transitionEdits:[UUID:[ClipAdjustment]]=[:]
        for transition in project.transitions {
            transitionEdits[transition.fromClipID,default:[]].append(.transitionOut)
            transitionEdits[transition.toClipID,default:[]].append(.transitionIn)
        }
        for clip in project.clips {
            guard let map = clip.timeMap, map.timelineStart >= 0, map.timelineEnd > map.timelineStart,
                  lookup[clip.id] == nil else { continue }
            let item = Entry(clip: clip, range: map.timelineStart..<map.timelineEnd,
                             adjustments:ClipAdjustment.active(in:clip,asset:media[clip.assetID],
                                transitions:transitionEdits[clip.id,default:[]]))
            grouped[clip.track, default: []].append(item)
            lookup[item.id] = item
            boundaries.append(map.timelineStart)
            boundaries.append(map.timelineEnd)
            length = max(length, map.timelineEnd)
        }
        boundaries.sort()
        var stops: [Int64] = []
        for tick in boundaries where stops.last != tick { stops.append(tick) }
        self.cuts = stops
        self.duration = length
        self.assets = media
        self.byID = lookup
        self.lanes = grouped.keys.sorted().map { track in
            let entries = grouped[track, default: []].sorted {
                if $0.range.lowerBound == $1.range.lowerBound { return $0.id.uuidString < $1.id.uuidString }
                return $0.range.lowerBound < $1.range.lowerBound
            }
            var cursor: Int64 = 0
            var gaps: [Gap] = []
            var kinds: Set<String> = []
            for item in entries {
                if cursor < item.range.lowerBound { gaps.append(Gap(range: cursor..<item.range.lowerBound)) }
                cursor = max(cursor, item.range.upperBound)
                if let asset = media[item.clip.assetID] { kinds.insert(asset.kind.rawValue) }
            }
            if cursor < length { gaps.append(Gap(range: cursor..<length)) }
            return Lane(track: track, entries: entries, gaps: gaps, kinds: kinds)
        }
    }

    public subscript(_ id: UUID) -> Entry? { byID[id] }

    public func adjacent(to tick: Int64, forward: Bool) -> Int64? {
        let position = cuts.firstIndexWhereOrdered { forward ? $0 > tick : $0 >= tick }
        let result = forward ? position : position - 1
        return cuts.indices.contains(result) ? cuts[result] : nil
    }
}

private extension Array {
    func firstIndexWhereOrdered(_ predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = low + (high - low) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
