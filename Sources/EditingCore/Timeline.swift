import Foundation

/// A project-owned media reference. `filename` is a basename, never a path.
/// A still image's duration is its virtual source length on the timeline.
public struct MediaAsset: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, audio, image }
    public var id: UUID
    public var filename: String
    public var kind: Kind
    public var durationTicks: Int64
    /// Absolute source-time observations. Nil means no caption data stored;
    /// an empty list records an explicit empty/cleared caption result.
    public var captionCues: [CaptionCue]?

    public init(id: UUID = UUID(), filename: String, kind: Kind, durationTicks: Int64,
                captionCues: [CaptionCue]? = nil) {
        self.id = id
        self.filename = filename
        self.kind = kind
        self.durationTicks = durationTicks
        self.captionCues = captionCues
    }

    private enum CodingKeys: String, CodingKey { case id, filename, kind, durationTicks, captionCues }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        filename = try c.decode(String.self, forKey: .filename)
        kind = try c.decode(Kind.self, forKey: .kind)
        durationTicks = try c.decode(Int64.self, forKey: .durationTicks)
        if !c.contains(.captionCues) {
            captionCues = nil
        } else if try c.decodeNil(forKey: .captionCues) {
            captionCues = nil
        } else {
            // Bound the cue list we allocate also when an unkeyed decoder
            // cannot report a count in advance.
            var input = try c.nestedUnkeyedContainer(forKey: .captionCues)
            var cues: [CaptionCue] = []
            if let count = input.count {
                guard count >= 0, count <= CaptionCue.maximumCountPerAsset
                else { throw TimelineError.captionLimitExceeded }
                cues.reserveCapacity(count)
            }
            while !input.isAtEnd {
                guard cues.count < CaptionCue.maximumCountPerAsset
                else { throw TimelineError.captionLimitExceeded }
                cues.append(try input.decode(CaptionCue.self))
            }
            captionCues = cues
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(filename, forKey: .filename)
        try c.encode(kind, forKey: .kind)
        try c.encode(durationTicks, forKey: .durationTicks)
        try c.encodeIfPresent(captionCues, forKey: .captionCues)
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
    /// A source-anchored linear amplitude envelope. Nil is unity gain, no fades.
    public var audioEnvelope: ClipAudioEnvelope?
    /// Camera movement on the selected source interval, preserved by trims and splits.
    public var motion: ClipMotion?

    public init(id: UUID = UUID(), assetID: UUID, sourceStartTicks: Int64 = 0,
                sourceDurationTicks: Int64, timelineStartTicks: Int64 = 0,
                track: Int = 0, reversed: Bool = false, visualLayout: ClipVisualLayout? = nil,
                audioEnvelope: ClipAudioEnvelope? = nil) {
        self.id = id
        self.assetID = assetID
        self.sourceStartTicks = sourceStartTicks
        self.sourceDurationTicks = sourceDurationTicks
        self.timelineStartTicks = timelineStartTicks
        self.track = track
        self.reversed = reversed
        self.visualLayout = visualLayout
        self.audioEnvelope = audioEnvelope
    }
}

public enum TimelineError: Error, Equatable, Sendable {
    case unsupportedFormat, invalidCanvas, duplicateAssetID, invalidAsset
    case duplicateClipID, missingAsset, missingClip, invalidRange, rangeOverflow
    case overlappingClips, invalidTrack, splitOutsideClip, trimOutsideClip
    case visualLayoutOnAudio
    case invalidAudioEnvelope, audioEnvelopeOutsideRange, audioEnvelopeOnImage, audioEnvelopeOnReversedClip
    case captionsOnImage, captionLimitExceeded, invalidCaptionText, captionOutsideRange
    case unsortedOrOverlappingCaptions, duplicateCaptionID
    case invalidTransition, invalidMotion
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
    public static let transitionFormatVersion: Int = 2
    // v3 is reserved by the extended-duration photo development builds.
    public static let motionFormatVersion: Int = 4

    public var assets: [MediaAsset]
    public var clips: [Clip]
    public var canvasWidth: Int
    public var canvasHeight: Int
    public var transitions: [ClipTransition]

    public init(assets: [MediaAsset] = [], clips: [Clip] = [],
                canvasWidth: Int = 1080, canvasHeight: Int = 1920,
                transitions: [ClipTransition] = []) {
        self.assets = assets
        self.clips = clips
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        self.transitions = transitions
    }

    private enum CodingKeys: String, CodingKey {
        case version, timescale, assets, clips, canvasWidth, canvasHeight, transitions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard [Self.formatVersion, Self.transitionFormatVersion, Self.motionFormatVersion].contains(version),
              try c.decode(Int32.self, forKey: .timescale) == Self.timescale
        else { throw TimelineError.unsupportedFormat }
        if version == Self.transitionFormatVersion || (version == Self.motionFormatVersion && c.contains(.transitions)) {
            transitions = try c.decode([ClipTransition].self, forKey: .transitions)
            guard !transitions.isEmpty else { throw TimelineError.unsupportedFormat }
        } else {
            guard !c.contains(.transitions) else { throw TimelineError.unsupportedFormat }
            transitions = []
        }
        assets = try c.decode([MediaAsset].self, forKey: .assets)
        clips = try c.decode([Clip].self, forKey: .clips)
        guard clips.contains(where: { $0.motion != nil }) == (version == Self.motionFormatVersion)
        else { throw TimelineError.unsupportedFormat }
        canvasWidth = try c.decode(Int.self, forKey: .canvasWidth)
        canvasHeight = try c.decode(Int.self, forKey: .canvasHeight)
        try validate()
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        var c = encoder.container(keyedBy: CodingKeys.self)
        // An older editor must not silently remove camera motion on autosave.
        let baseVersion = transitions.isEmpty ? Self.formatVersion : Self.transitionFormatVersion
        try c.encode(clips.contains(where: { $0.motion != nil }) ? Self.motionFormatVersion : baseVersion,
                     forKey: .version)
        try c.encode(Self.timescale, forKey: .timescale)
        try c.encode(assets, forKey: .assets)
        try c.encode(clips, forKey: .clips)
        try c.encode(canvasWidth, forKey: .canvasWidth)
        try c.encode(canvasHeight, forKey: .canvasHeight)
        if !transitions.isEmpty { try c.encode(transitions, forKey: .transitions) }
    }

    /// The clip array is not a timeline ordering contract. Adjacent clips on a track
    /// are legal. Simultaneous clips on different tracks are legal.
    public func validate() throws {
        guard canvasWidth > 0, canvasHeight > 0 else { throw TimelineError.invalidCanvas }
        var assetsByID: [UUID: MediaAsset] = [:]
        var captionIDs = Set<UUID>()
        for asset in assets {
            guard asset.durationTicks > 0, !asset.filename.isEmpty, asset.filename != ".",
                  asset.filename != "..", !asset.filename.contains("/"),
                  !asset.filename.contains("\\"), !asset.filename.utf8.contains(0)
            else { throw TimelineError.invalidAsset }
            guard assetsByID.updateValue(asset, forKey: asset.id) == nil
            else { throw TimelineError.duplicateAssetID }
            if let cues = asset.captionCues {
                guard asset.kind != .image else { throw TimelineError.captionsOnImage }
                try CaptionCue.validate(cues, start: 0, end: asset.durationTicks, seen: &captionIDs)
            }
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
            if let motion = clip.motion {
                guard asset.kind != .audio, !clip.reversed, clip.visualLayout?.webcam == nil,
                      motion.sourceStartTicks >= 0, motion.sourceStartTicks <= clip.sourceStartTicks,
                      motion.sourceEndTicks >= sourceEnd, motion.sourceEndTicks <= asset.durationTicks
                else { throw TimelineError.invalidMotion }
            }
            if let envelope = clip.audioEnvelope {
                guard asset.kind != .image else { throw TimelineError.audioEnvelopeOnImage }
                guard !clip.reversed else { throw TimelineError.audioEnvelopeOnReversedClip }
                guard envelope.sourceStartTicks <= clip.sourceStartTicks,
                      envelope.sourceEndTicks >= sourceEnd,
                      envelope.sourceEndTicks <= asset.durationTicks
                else { throw TimelineError.audioEnvelopeOutsideRange }
            }
            let timelineEnd = try checkedEnd(clip.timelineStartTicks, clip.sourceDurationTicks)
            if let prior = endsByTrack[clip.track], clip.timelineStartTicks < prior {
                throw TimelineError.overlappingClips
            }
            endsByTrack[clip.track] = timelineEnd
        }
        _ = try transitionWindows()
    }

    /// Replaces only the selected half-open source interval. Incoming cues must
    /// be sorted, disjoint, and completely within that interval (exact endpoints
    /// are permitted). Unselected portions of old cues retain their text and
    /// identity; when one old cue spans both boundaries, its right fragment
    /// receives a fresh identity. Neither source files nor clip timing changes.
    public mutating func replaceCaptions(assetID: UUID, sourceStartTicks: Int64,
                                         sourceDurationTicks: Int64, with cues: [CaptionCue]) throws {
        try validate()
        guard let index = assets.firstIndex(where: { $0.id == assetID }) else {
            throw TimelineError.missingAsset
        }
        let asset = assets[index]
        guard asset.kind != .image else { throw TimelineError.captionsOnImage }
        let sliceEnd = try checkedEnd(sourceStartTicks, sourceDurationTicks)
        guard sliceEnd <= asset.durationTicks else { throw TimelineError.captionOutsideRange }

        var incomingIDs = Set<UUID>()
        try CaptionCue.validate(cues, start: sourceStartTicks, end: sliceEnd, seen: &incomingIDs)
        var before: [CaptionCue] = [], after: [CaptionCue] = []
        for old in asset.captionCues ?? [] {
            let oldEnd = try old.checkedEndTicks()
            if oldEnd <= sourceStartTicks {
                before.append(old)
            } else if old.startTicks >= sliceEnd {
                after.append(old)
            } else {
                if old.startTicks < sourceStartTicks {
                    var prefix = old
                    prefix.durationTicks = sourceStartTicks - old.startTicks
                    before.append(prefix)
                }
                if oldEnd > sliceEnd {
                    var suffix = old
                    suffix.startTicks = sliceEnd
                    suffix.durationTicks = oldEnd - sliceEnd
                    if old.startTicks < sourceStartTicks {
                        // Only a spanning cue needs an additional ID. Check it
                        // against the project's existing and incoming IDs.
                        repeat {
                            suffix.id = UUID()
                        } while incomingIDs.contains(suffix.id) || assets.contains(where: {
                            $0.captionCues?.contains(where: { $0.id == suffix.id }) == true
                        })
                    }
                    after.append(suffix)
                }
            }
        }
        guard before.count + cues.count + after.count <= CaptionCue.maximumCountPerAsset
        else { throw TimelineError.captionLimitExceeded }
        // Three already sorted, nonoverlapping groups. No sort or extra copy
        // of unrelated assets' transcript arrays is needed.
        before.append(contentsOf: cues)
        before.append(contentsOf: after)
        var candidate = self
        candidate.assets[index].captionCues = before
        try candidate.validate() // also protects IDs in preserved fragments/other assets
        self = candidate
    }

    private func index(_ id: UUID) throws -> Int {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { throw TimelineError.missingClip }
        return i
    }

    /// Reanchors gain/fades to the clip's current source interval. Unity gain
    /// with no fades resets the optional envelope. Custom gain/fades require
    /// forward video or audio; failed changes leave the project untouched.
    public mutating func setAudioEnvelope(clipID: UUID, gainPercent: Int,
                                          fadeInTicks: Int64, fadeOutTicks: Int64) throws {
        try validate()
        let i = try index(clipID)
        let clip = clips[i]
        guard let envelope = ClipAudioEnvelope(sourceStartTicks: clip.sourceStartTicks,
                                               sourceDurationTicks: clip.sourceDurationTicks,
                                               gainPercent: gainPercent,
                                               fadeInTicks: fadeInTicks, fadeOutTicks: fadeOutTicks)
        else { throw TimelineError.invalidAudioEnvelope }
        var candidate = self
        candidate.clips[i].audioEnvelope = gainPercent == 100 && fadeInTicks == 0 && fadeOutTicks == 0
            ? nil : envelope
        try candidate.validate()
        self = candidate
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
        pruneTransitions()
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
        for t in transitions.indices where transitions[t].fromClipID == original.id {
            transitions[t].fromClipID = newID
        }
        pruneTransitions()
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
        pruneTransitions()
    }

    public mutating func reverse(clipID: UUID) throws {
        try validate()
        let i = try index(clipID)
        guard clips[i].audioEnvelope == nil else { throw TimelineError.audioEnvelopeOnReversedClip }
        guard clips[i].motion == nil else { throw TimelineError.invalidMotion }
        clips[i].reversed.toggle()
        pruneTransitions()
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
