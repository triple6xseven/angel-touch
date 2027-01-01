// SPDX-License-Identifier: MIT
import Foundation

/// A deliberate, bounded snapshot of displayed sounds in timeline order.
/// Captures full item revisions, not just identifiers, and never truncates.
public struct SoundTimelineAdmission: Equatable, Sendable {
    public static let maximumCount = ImportBatch.maximumCount
    public static let maximumBytes: Int64 = 512 * 1_024 * 1_024
    public let items: [SoundShelf.Item]
    public let bytes: Int64

    public init(_ items: [SoundShelf.Item]) throws {
        guard !items.isEmpty, items.count <= Self.maximumCount else { throw SoundShelf.Issue.full }
        var seen = Set<UUID>()
        var total: Int64 = 0
        for item in items {
            guard seen.insert(item.id).inserted else { throw SoundShelf.Issue.duplicate }
            guard item.bytes <= Self.maximumBytes-total else { throw SoundShelf.Issue.tooLarge }
            total += item.bytes
        }
        self.items = items
        bytes = total
    }

    /// Check all captured revisions before admitting any project import.
    public func validate(available: [SoundShelf.Item]) throws {
        let current = Dictionary(available.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        guard items.allSatisfy({ current[$0.id] == $0 }) else { throw SoundShelf.Issue.stale }
    }
}

/// Display-only estimate. ImportBatch and the decoded file durations remain
/// authoritative; the preview never trims or changes the approved selection.
public struct SoundTimelineDestination: Equatable, Sendable {
    public struct Preview: Equatable, Sendable {
        public let audioEndTicks: Int64
        public let picturelessTailTicks: Int64
    }
    public let audioLaneEndTicks: Int64
    public let pictureEndTicks: Int64?

    public init(audioLaneEndTicks: Int64, pictureEndTicks: Int64?) {
        self.audioLaneEndTicks = audioLaneEndTicks
        self.pictureEndTicks = pictureEndTicks
    }

    public init(project: Project) {
        let pictures = Set(project.assets.filter { $0.kind == .video || $0.kind == .image }.map(\.id))
        var audio: Int64 = 0
        var picture: Int64?
        for clip in project.clips where clip.track == 1 || pictures.contains(clip.assetID) {
            let (end, overflow) = clip.timelineStartTicks.addingReportingOverflow(clip.timelineDurationTicks)
            guard !overflow, end >= 0 else {
                self.init(audioLaneEndTicks: -1, pictureEndTicks: nil)
                return
            }
            if clip.track == 1 { audio = max(audio, end) }
            if pictures.contains(clip.assetID) { picture = max(picture ?? 0, end) }
        }
        self.init(audioLaneEndTicks: audio, pictureEndTicks: picture)
    }

    public func preview(_ admission: SoundTimelineAdmission) -> Preview? {
        guard audioLaneEndTicks >= 0, pictureEndTicks.map({ $0 >= 0 }) ?? true else { return nil }
        var end = audioLaneEndTicks
        for item in admission.items {
            guard let ticks = Int64(exactly: (item.duration * Double(Project.timescale)).rounded(.towardZero)),
                  ticks > 0 else { return nil }
            let (next, overflow) = end.addingReportingOverflow(ticks)
            guard !overflow else { return nil }
            end = next
        }
        return Preview(audioEndTicks: end, picturelessTailTicks: pictureEndTicks.map { max(0, end - $0) } ?? 0)
    }
}
