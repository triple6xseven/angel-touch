import Foundation

/// A project-owned media reference. `filename` is a basename, never a path.
/// A still image's duration is its virtual source length on the timeline.
public struct MediaAsset: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, audio, image }
    public var id: UUID
    public var filename: String
    public var kind: Kind
    public var durationTicks: Int64

    public init(id: UUID = UUID(), filename: String, kind: Kind, durationTicks: Int64) {
        self.id = id
        self.filename = filename
        self.kind = kind
        self.durationTicks = durationTicks
    }
}

/// A non-destructive reference to [sourceStartTicks, sourceStartTicks + sourceDurationTicks).
/// Time on the timeline always increases; reverse only changes source traversal order.
public struct Clip: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var assetID: UUID
    public var sourceStartTicks: Int64
    public var sourceDurationTicks: Int64
    public var timelineStartTicks: Int64
    public var track: Int
    public var reversed: Bool
    /// A frame-space crop or synchronized two-region stack. Nil preserves the original framing.
    public var visualLayout: ClipVisualLayout?

    public init(id: UUID = UUID(), assetID: UUID, sourceStartTicks: Int64 = 0,
                sourceDurationTicks: Int64, timelineStartTicks: Int64 = 0,
                track: Int = 0, reversed: Bool = false, visualLayout: ClipVisualLayout? = nil) {
        self.id = id
        self.assetID = assetID
        self.sourceStartTicks = sourceStartTicks
        self.sourceDurationTicks = sourceDurationTicks
        self.timelineStartTicks = timelineStartTicks
        self.track = track
        self.reversed = reversed
        self.visualLayout = visualLayout
    }
}

public enum TimelineError: Error, Equatable, Sendable {
    case unsupportedFormat, invalidCanvas, duplicateAssetID, invalidAsset
    case duplicateClipID, missingAsset, missingClip, invalidRange, rangeOverflow
    case overlappingClips, invalidTrack, splitOutsideClip, trimOutsideClip
    case visualLayoutOnAudio
}

private func checkedEnd(_ start: Int64, _ duration: Int64) throws -> Int64 {
    guard start >= 0, duration > 0 else { throw TimelineError.invalidRange }
    let (end, overflow) = start.addingReportingOverflow(duration)
    guard !overflow else { throw TimelineError.rangeOverflow }
    return end
}

public struct Project: Codable, Equatable, Sendable {
    public static let timescale: Int32 = 600
    public static let formatVersion: Int = 1

    public var assets: [MediaAsset]
    public var clips: [Clip]
    public var canvasWidth: Int
    public var canvasHeight: Int

    public init(assets: [MediaAsset] = [], clips: [Clip] = [],
                canvasWidth: Int = 1080, canvasHeight: Int = 1920) {
        self.assets = assets
        self.clips = clips
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
    }

    private enum CodingKeys: String, CodingKey {
        case version, timescale, assets, clips, canvasWidth, canvasHeight
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard try c.decode(Int.self, forKey: .version) == Self.formatVersion,
              try c.decode(Int32.self, forKey: .timescale) == Self.timescale
        else { throw TimelineError.unsupportedFormat }
        assets = try c.decode([MediaAsset].self, forKey: .assets)
        clips = try c.decode([Clip].self, forKey: .clips)
        canvasWidth = try c.decode(Int.self, forKey: .canvasWidth)
        canvasHeight = try c.decode(Int.self, forKey: .canvasHeight)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Self.formatVersion, forKey: .version)
        try c.encode(Self.timescale, forKey: .timescale)
        try c.encode(assets, forKey: .assets)
        try c.encode(clips, forKey: .clips)
        try c.encode(canvasWidth, forKey: .canvasWidth)
        try c.encode(canvasHeight, forKey: .canvasHeight)
    }

    /// The clip array is not a timeline ordering contract. Adjacent clips on a track
    /// are legal. Simultaneous clips on different tracks are legal.
    public func validate() throws {
        guard canvasWidth > 0, canvasHeight > 0 else { throw TimelineError.invalidCanvas }
        var assetsByID: [UUID: MediaAsset] = [:]
        for asset in assets {
            guard asset.durationTicks > 0, !asset.filename.isEmpty, asset.filename != ".",
                  asset.filename != "..", !asset.filename.contains("/"),
                  !asset.filename.contains("\\"), !asset.filename.utf8.contains(0)
            else { throw TimelineError.invalidAsset }
            guard assetsByID.updateValue(asset, forKey: asset.id) == nil
            else { throw TimelineError.duplicateAssetID }
        }
        var seen = Set<UUID>()
        var endsByTrack: [Int: Int64] = [:]
        let ordered = clips.sorted {
            $0.track == $1.track ? $0.timelineStartTicks < $1.timelineStartTicks : $0.track < $1.track
        }
        for clip in ordered {
            guard seen.insert(clip.id).inserted else { throw TimelineError.duplicateClipID }
            guard let asset = assetsByID[clip.assetID] else { throw TimelineError.missingAsset }
            guard clip.visualLayout == nil || asset.kind != .audio
            else { throw TimelineError.visualLayoutOnAudio }
            guard clip.track >= 0 else { throw TimelineError.invalidTrack }
            let sourceEnd = try checkedEnd(clip.sourceStartTicks, clip.sourceDurationTicks)
            guard sourceEnd <= asset.durationTicks else { throw TimelineError.invalidRange }
            let timelineEnd = try checkedEnd(clip.timelineStartTicks, clip.sourceDurationTicks)
            if let prior = endsByTrack[clip.track], clip.timelineStartTicks < prior {
                throw TimelineError.overlappingClips
            }
            endsByTrack[clip.track] = timelineEnd
        }
    }

    private func index(_ id: UUID) throws -> Int {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { throw TimelineError.missingClip }
        return i
    }

    /// Restricts the existing source interval (does not extend it). Non-ripple:
    /// the first remaining source frame stays where it was on the timeline.
    public mutating func trim(clipID: UUID, sourceStartTicks: Int64, sourceDurationTicks: Int64) throws {
        try validate()
        let i = try index(clipID)
        var clip = clips[i]
        let end = try checkedEnd(sourceStartTicks, sourceDurationTicks)
        let oldEnd = try checkedEnd(clip.sourceStartTicks, clip.sourceDurationTicks)
        guard sourceStartTicks >= clip.sourceStartTicks, end <= oldEnd
        else { throw TimelineError.trimOutsideClip }
        // Each difference is <= the original duration; the original timeline end was validated.
        clip.timelineStartTicks += clip.reversed ? oldEnd - end : sourceStartTicks - clip.sourceStartTicks
        clip.sourceStartTicks = sourceStartTicks
        clip.sourceDurationTicks = sourceDurationTicks
        clips[i] = clip
    }

    /// Splits at an absolute timeline tick. The left clip keeps its identity.
    @discardableResult
    public mutating func split(clipID: UUID, atTimelineTick tick: Int64, newID: UUID = UUID()) throws -> UUID {
        try validate()
        let i = try index(clipID)
        let original = clips[i]
        guard tick > original.timelineStartTicks,
              tick < (try checkedEnd(original.timelineStartTicks, original.sourceDurationTicks))
        else { throw TimelineError.splitOutsideClip }
        guard !clips.contains(where: { $0.id == newID }) else { throw TimelineError.duplicateClipID }
        let leftLength = tick - original.timelineStartTicks
        let rightLength = original.sourceDurationTicks - leftLength
        var left = original
        var right = original
        left.sourceDurationTicks = leftLength
        right.sourceDurationTicks = rightLength
        right.id = newID
        right.timelineStartTicks = tick
        if original.reversed {
            left.sourceStartTicks += rightLength
        } else {
            right.sourceStartTicks += leftLength
        }
        clips[i] = left
        clips.insert(right, at: i + 1)
        return newID
    }

    /// Appends the duplicate at the end of its track without copying media.
    @discardableResult
    public mutating func duplicate(clipID: UUID, newID: UUID = UUID()) throws -> UUID {
        try validate()
        var copy = clips[try index(clipID)]
        guard !clips.contains(where: { $0.id == newID }) else { throw TimelineError.duplicateClipID }
        var trackEnd: Int64 = 0
        for other in clips where other.track == copy.track {
            trackEnd = max(trackEnd, try checkedEnd(other.timelineStartTicks, other.sourceDurationTicks))
        }
        _ = try checkedEnd(trackEnd, copy.sourceDurationTicks)
        copy.id = newID
        copy.timelineStartTicks = trackEnd
        clips.append(copy)
        return newID
    }

    /// A non-ripple removal. The original media reference remains in the project.
    public mutating func delete(clipID: UUID) throws {
        try validate()
        let i = try index(clipID)
        clips.remove(at: i)
    }

    public mutating func reverse(clipID: UUID) throws {
        try validate()
        let i = try index(clipID)
        clips[i].reversed.toggle()
    }
}

/// Bounded, transactional undo history. Value snapshots share array storage until
/// edited; history never stores a decoded frame or media file. No-op edits preserve redo.
public struct ProjectHistory: Sendable {
    public private(set) var current: Project
    private var past: [Project] = []
    private var future: [Project] = []
    private let capacity: Int

    public init(_ project: Project, capacity: Int = 32) throws {
        try project.validate()
        current = project
        self.capacity = max(0, capacity)
    }

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    public mutating func edit(_ body: (inout Project) throws -> Void) throws {
        var next = current
        try body(&next)
        try next.validate()
        guard next != current else { return }
        if capacity > 0 {
            if past.count == capacity { past.removeFirst() }
            past.append(current)
        }
        current = next
        future.removeAll(keepingCapacity: true)
    }

    public mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(current)
        current = previous
    }

    public mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(current)
        current = next
    }
}
