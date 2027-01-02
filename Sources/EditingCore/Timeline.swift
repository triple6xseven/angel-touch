import Foundation

/// A project-owned media reference. `filename` is a basename, never a path.
/// A still image's duration is its virtual source length on the timeline.
public struct MediaAsset: Identifiable, Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, audio, image, subjectMatte }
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
    /// A non-destructive linear SDR color grade. Nil preserves original color.
    public var colorGrade: ClipColorGrade?
    /// A source-space green-screen matte; nil leaves the picture opaque.
    public var chromaKey: ChromaKeySettings?
    /// Camera movement on the selected source interval, preserved by trims and splits.
    public var motion: ClipMotion?
    /// Editable local privacy mask in raw source coordinates.
    public var privacyMask: PrivacyMask?
    /// Real clean reference frame patch for a static camera shot.
    public var cleanPlate: CleanPlate?
    public var subjectMatte: SubjectMatte?
    /// Nil is normal playback; only a v7 project may persist nonunit rates.
    public var playbackSpeed: PlaybackSpeed?
    /// Exact piecewise forward rate, mutually exclusive with playbackSpeed.
    public var velocityPlan: VelocityPlan?
    /// Legacy single effect (v9). Multiple effects use the v10 stack;
    /// deliberately never serialize both or a one-element stack.
    public var pictureEffect: TimedPictureEffect?
    public var pictureEffectStack: [TimedPictureEffect]?
    public var pictureEffects: [TimedPictureEffect] {
        if let pictureEffectStack { return pictureEffectStack }
        if let pictureEffect { return [pictureEffect] }
        return []
    }
    public var hasPictureEffects: Bool { pictureEffect != nil || pictureEffectStack != nil }

    public init(id: UUID = UUID(), assetID: UUID, sourceStartTicks: Int64 = 0,
                sourceDurationTicks: Int64, timelineStartTicks: Int64 = 0,
                track: Int = 0, reversed: Bool = false, visualLayout: ClipVisualLayout? = nil,
                audioEnvelope: ClipAudioEnvelope? = nil, colorGrade: ClipColorGrade? = nil,
                chromaKey: ChromaKeySettings? = nil, motion: ClipMotion? = nil, privacyMask: PrivacyMask? = nil, cleanPlate: CleanPlate? = nil, playbackSpeed: PlaybackSpeed? = nil, velocityPlan: VelocityPlan? = nil, pictureEffect: TimedPictureEffect? = nil, pictureEffectStack: [TimedPictureEffect]? = nil, subjectMatte: SubjectMatte? = nil) {
        self.id = id
        self.assetID = assetID
        self.sourceStartTicks = sourceStartTicks
        self.sourceDurationTicks = sourceDurationTicks
        self.timelineStartTicks = timelineStartTicks
        self.track = track
        self.reversed = reversed
        self.visualLayout = visualLayout
        self.audioEnvelope = audioEnvelope
        self.colorGrade = colorGrade
        self.chromaKey = chromaKey
        self.motion = motion
        self.privacyMask = privacyMask
        self.cleanPlate = cleanPlate
        self.subjectMatte = subjectMatte
        self.playbackSpeed = playbackSpeed
        self.velocityPlan = velocityPlan
        self.pictureEffect = pictureEffect
        self.pictureEffectStack = pictureEffectStack
    }
}

public enum TimelineError: Error, Equatable, Sendable {
    case unsupportedFormat, invalidCanvas, duplicateAssetID, invalidAsset
    case duplicateClipID, missingAsset, missingClip, invalidRange, rangeOverflow
    case overlappingClips, invalidTrack, splitOutsideClip, trimOutsideClip
    case visualLayoutOnAudio
    case colorGradeOnAudio, colorGradeOnReversedClip
    case chromaKeyOnAudio, chromaKeyOnReversedClip, overlayUnavailable
    case invalidAudioEnvelope, audioEnvelopeOutsideRange, audioEnvelopeOnImage, audioEnvelopeOnReversedClip
    case captionsOnImage, captionLimitExceeded, invalidCaptionText, captionOutsideRange
    case unsortedOrOverlappingCaptions, duplicateCaptionID
    case invalidTransition, invalidMotion, invalidPrivacyMask, invalidCleanPlate, invalidPictureEffect, invalidSubjectMatte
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
    public static let extendedPhotoFormatVersion: Int = 3
    // v3 is reserved by the extended-duration photo development builds.
    public static let motionFormatVersion: Int = 4
    public static let privacyFormatVersion: Int = 5
    public static let cleanPlateFormatVersion: Int = 6
    public static let speedFormatVersion: Int = 7
    public static let velocityFormatVersion: Int = 8
    public static let pictureEffectFormatVersion: Int = 9
    public static let pictureEffectStackFormatVersion: Int = 10
    public static let subjectMatteFormatVersion: Int = 11
    public static let creativeTransitionFormatVersion: Int = 12
    public static let multiZoneFormatVersion: Int = 13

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
        var catalog: CatalogValidation? = nil
        try self.init(from: decoder, sharedCatalog: &catalog)
    }

    /// Sequence documents reuse the exact existing version and validation
    /// rules while keeping their asset catalog outside every timeline. The
    /// context belongs only to this decode, and owns the shared asset value.
    init(from decoder: Decoder, sharedCatalog: inout CatalogValidation?) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let version = try c.decode(Int.self, forKey: .version)
        guard [Self.formatVersion, Self.transitionFormatVersion, Self.extendedPhotoFormatVersion,
               Self.motionFormatVersion, Self.privacyFormatVersion, Self.cleanPlateFormatVersion, Self.speedFormatVersion, Self.velocityFormatVersion, Self.pictureEffectFormatVersion, Self.pictureEffectStackFormatVersion, Self.subjectMatteFormatVersion, Self.creativeTransitionFormatVersion, Self.multiZoneFormatVersion].contains(version),
              try c.decode(Int32.self, forKey: .timescale) == Self.timescale
        else { throw TimelineError.unsupportedFormat }
        if version == Self.transitionFormatVersion ||
            ([Self.extendedPhotoFormatVersion, Self.motionFormatVersion, Self.privacyFormatVersion, Self.cleanPlateFormatVersion, Self.speedFormatVersion, Self.velocityFormatVersion, Self.pictureEffectFormatVersion, Self.pictureEffectStackFormatVersion, Self.subjectMatteFormatVersion, Self.creativeTransitionFormatVersion, Self.multiZoneFormatVersion].contains(version) && c.contains(.transitions)) {
            transitions = try c.decode([ClipTransition].self, forKey: .transitions)
            guard !transitions.isEmpty else { throw TimelineError.unsupportedFormat }
        } else {
            guard !c.contains(.transitions) else { throw TimelineError.unsupportedFormat }
            transitions = []
        }
        if let sharedCatalog {
            guard !c.contains(.assets) else { throw TimelineError.unsupportedFormat }
            assets = sharedCatalog.assets
            var values = try c.nestedUnkeyedContainer(forKey: .clips)
            if let count = values.count, count > ProjectDocument.maximumClips {
                throw SequenceDocumentError.capacity
            }
            var bounded: [Clip] = []
            while !values.isAtEnd {
                guard bounded.count < ProjectDocument.maximumClips else { throw SequenceDocumentError.capacity }
                bounded.append(try values.decode(Clip.self))
            }
            clips = bounded
        } else {
            assets = try c.decode([MediaAsset].self, forKey: .assets)
            clips = try c.decode([Clip].self, forKey: .clips)
        }
        guard clips.contains(where: { !($0.visualLayout?.extraWindows.isEmpty ?? true) }) == (version == Self.multiZoneFormatVersion),
              version > Self.creativeTransitionFormatVersion || transitions.contains(where: { $0.style != .black }) == (version == Self.creativeTransitionFormatVersion),
              version > Self.subjectMatteFormatVersion || assets.contains(where: { $0.kind == .subjectMatte }) == (version == Self.subjectMatteFormatVersion),
              version > Self.pictureEffectStackFormatVersion || clips.contains(where: { $0.pictureEffectStack != nil }) == (version == Self.pictureEffectStackFormatVersion),
              version > Self.pictureEffectFormatVersion || clips.contains(where: { $0.pictureEffect != nil }) == (version == Self.pictureEffectFormatVersion),
              version > Self.velocityFormatVersion || clips.contains(where: { $0.velocityPlan != nil }) == (version == Self.velocityFormatVersion),
              version > Self.speedFormatVersion || clips.contains(where: { $0.playbackSpeed != nil }) == (version == Self.speedFormatVersion),
              version > Self.cleanPlateFormatVersion || clips.contains(where: { $0.cleanPlate != nil }) == (version == Self.cleanPlateFormatVersion),
              version > Self.privacyFormatVersion || clips.contains(where: { $0.privacyMask != nil }) == (version == Self.privacyFormatVersion),
              version > Self.motionFormatVersion || clips.contains(where: { $0.motion != nil }) == (version == Self.motionFormatVersion)
        else { throw TimelineError.unsupportedFormat }
        canvasWidth = try c.decode(Int.self, forKey: .canvasWidth)
        canvasHeight = try c.decode(Int.self, forKey: .canvasHeight)
        guard [Self.motionFormatVersion, Self.privacyFormatVersion, Self.cleanPlateFormatVersion, Self.speedFormatVersion, Self.velocityFormatVersion, Self.pictureEffectFormatVersion, Self.pictureEffectStackFormatVersion, Self.subjectMatteFormatVersion, Self.creativeTransitionFormatVersion, Self.multiZoneFormatVersion].contains(version) || (version == Self.extendedPhotoFormatVersion) == isExtendedPhotoProject
        else { throw TimelineError.unsupportedFormat }
        if var catalog = sharedCatalog {
            try catalog.validateTimeline(clips: clips, canvasWidth: canvasWidth,
                                         canvasHeight: canvasHeight, transitions: transitions)
            sharedCatalog = catalog
        } else {
            try validate()
        }
    }

    private var isExtendedPhotoProject: Bool {
        assets.contains { $0.kind == .image && $0.durationTicks > 3 * Int64(Self.timescale) }
    }

    public func encode(to encoder: Encoder) throws {
        try validate()
        try encodeFields(to: encoder, includeAssets: true)
    }

    private func encodeFields(to encoder: Encoder, includeAssets: Bool) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let version: Int
        if clips.contains(where: { !($0.visualLayout?.extraWindows.isEmpty ?? true) }) { version = Self.multiZoneFormatVersion }
        else if transitions.contains(where: { $0.style != .black }) { version = Self.creativeTransitionFormatVersion }
        else if assets.contains(where: { $0.kind == .subjectMatte }) { version = Self.subjectMatteFormatVersion }
        else if clips.contains(where: { $0.pictureEffectStack != nil }) { version = Self.pictureEffectStackFormatVersion }
        else if clips.contains(where: { $0.pictureEffect != nil }) { version = Self.pictureEffectFormatVersion }
        else if clips.contains(where: { $0.velocityPlan != nil }) { version = Self.velocityFormatVersion }
        else if clips.contains(where: { $0.playbackSpeed != nil }) { version = Self.speedFormatVersion }
        else if clips.contains(where: { $0.cleanPlate != nil }) { version = Self.cleanPlateFormatVersion }
        else if clips.contains(where: { $0.privacyMask != nil }) { version = Self.privacyFormatVersion }
        else if clips.contains(where: { $0.motion != nil }) { version = Self.motionFormatVersion }
        else if isExtendedPhotoProject { version = Self.extendedPhotoFormatVersion }
        else { version = transitions.isEmpty ? Self.formatVersion : Self.transitionFormatVersion }
        try c.encode(version, forKey: .version)
        try c.encode(Self.timescale, forKey: .timescale)
        if includeAssets { try c.encode(assets, forKey: .assets) }
        try c.encode(clips, forKey: .clips)
        try c.encode(canvasWidth, forKey: .canvasWidth)
        try c.encode(canvasHeight, forKey: .canvasHeight)
        if !transitions.isEmpty { try c.encode(transitions, forKey: .transitions) }
    }

    /// One immutable asset snapshot per validation, decode, or encode
    /// operation. No shared or persistent cache; callers supply timeline
    /// fields rather than a Project with a potentially different catalog.
    struct CatalogValidation {
        let assets: [MediaAsset]
        private var validatedIndex: [UUID: MediaAsset]?

        init(assets: [MediaAsset]) { self.assets = assets }

        mutating func validateTimeline(clips: [Clip], canvasWidth: Int,
                                       canvasHeight: Int, transitions: [ClipTransition]) throws {
            guard canvasWidth > 0, canvasHeight > 0 else { throw TimelineError.invalidCanvas }
            if validatedIndex == nil {
                validatedIndex = try Project.validatedAssetIndex(assets)
            }
            guard let index = validatedIndex else { throw TimelineError.invalidAsset }
            let snapshot = Project(assets: assets, clips: clips, canvasWidth: canvasWidth,
                                   canvasHeight: canvasHeight, transitions: transitions)
            try snapshot.validateTimeline(assetsByID: index)
        }

        mutating func encodeTimeline(to encoder: Encoder, clips: [Clip], canvasWidth: Int,
                                     canvasHeight: Int, transitions: [ClipTransition]) throws {
            try validateTimeline(clips: clips, canvasWidth: canvasWidth,
                                 canvasHeight: canvasHeight, transitions: transitions)
            let snapshot = Project(assets: assets, clips: clips, canvasWidth: canvasWidth,
                                   canvasHeight: canvasHeight, transitions: transitions)
            try snapshot.encodeFields(to: encoder, includeAssets: false)
        }
    }

    /// The clip array is not a timeline ordering contract. Adjacent clips on a track
    /// are legal. Simultaneous clips on different tracks are legal.
    public func validate() throws {
        var catalog = CatalogValidation(assets: assets)
        try catalog.validateTimeline(clips: clips, canvasWidth: canvasWidth,
                                     canvasHeight: canvasHeight, transitions: transitions)
    }

    private static func validatedAssetIndex(_ assets: [MediaAsset]) throws -> [UUID: MediaAsset] {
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
                guard asset.kind != .image,asset.kind != .subjectMatte else { throw TimelineError.captionsOnImage }
                try CaptionCue.validate(cues, start: 0, end: asset.durationTicks, seen: &captionIDs)
            }
        }
        return assetsByID
    }

    private func validateTimeline(assetsByID: [UUID: MediaAsset]) throws {
        var seen = Set<UUID>()
        var endsByTrack: [Int: Int64] = [:]
        let ordered = clips.sorted {
            $0.track == $1.track ? $0.timelineStartTicks < $1.timelineStartTicks : $0.track < $1.track
        }
        for clip in ordered {
            guard seen.insert(clip.id).inserted else { throw TimelineError.duplicateClipID }
            guard let asset = assetsByID[clip.assetID] else { throw TimelineError.missingAsset }
            guard asset.kind != .subjectMatte else { throw TimelineError.invalidSubjectMatte }
            guard clip.visualLayout == nil || asset.kind != .audio
            else { throw TimelineError.visualLayoutOnAudio }
            if clip.chromaKey != nil {
                guard asset.kind != .audio else { throw TimelineError.chromaKeyOnAudio }
                guard !clip.reversed else { throw TimelineError.chromaKeyOnReversedClip }
            }
            if clip.colorGrade != nil {
                guard asset.kind != .audio else { throw TimelineError.colorGradeOnAudio }
                guard !clip.reversed else { throw TimelineError.colorGradeOnReversedClip }
            }
            guard clip.track >= 0 else { throw TimelineError.invalidTrack }
            let sourceEnd = try checkedEnd(clip.sourceStartTicks, clip.sourceDurationTicks)
            guard sourceEnd <= asset.durationTicks else { throw TimelineError.invalidRange }
            if let matte=clip.subjectMatte {
                guard asset.kind == .video,!clip.reversed,clip.chromaKey==nil,clip.cleanPlate==nil,
                      !clip.hasPictureEffects,let coverage=assetsByID[matte.assetID],
                      coverage.kind == .subjectMatte,
                      matte.covers(start:clip.sourceStartTicks,end:sourceEnd,sourceEnd:asset.durationTicks,matteDuration:coverage.durationTicks)
                else {throw TimelineError.invalidSubjectMatte}
            }
            if clip.hasPictureEffects {
                let effects = clip.pictureEffects
                // Opaque forward pictures only. Reject noncanonical dual
                // representation instead of silently ignoring any effect.
                guard asset.kind != .audio, !clip.reversed, clip.chromaKey == nil,
                      clip.pictureEffectStack == nil || (clip.pictureEffect == nil && effects.count >= 2),
                      TimedPictureEffect.acceptsStack(effects),
                      effects.allSatisfy({ $0.sourceEnd <= asset.durationTicks })
                else { throw TimelineError.invalidPictureEffect }
            }
            if let speed = clip.playbackSpeed {
                guard asset.kind != .image, !clip.reversed else { throw PlaybackSpeedError.unsupportedClip }
                guard speed.duration(forSourceTicks: clip.sourceDurationTicks) != nil
                else { throw PlaybackSpeedError.unalignedBoundary }
            }
            if let curve = clip.velocityPlan {
                guard asset.kind != .image, !clip.reversed, clip.playbackSpeed == nil
                else { throw PlaybackSpeedError.unsupportedClip }
                guard curve.sourceDuration == clip.sourceDurationTicks, !curve.isUnitSpeed
                else { throw PlaybackSpeedError.unalignedBoundary }
            }
            if let plate = clip.cleanPlate {
                guard asset.kind == .video, !clip.reversed, plate.referenceSourceTick < asset.durationTicks
                else { throw TimelineError.invalidCleanPlate }
            }
            if let mask = clip.privacyMask {
                guard asset.kind != .audio, !clip.reversed, (!mask.isTracked || asset.kind == .video),
                      mask.covers(start: clip.sourceStartTicks, end: sourceEnd, assetEnd: asset.durationTicks)
                else { throw TimelineError.invalidPrivacyMask }
            }
            if let motion = clip.motion {
                guard asset.kind != .audio, !clip.reversed, clip.visualLayout?.webcam == nil,
                      motion.sourceStartTicks >= 0, motion.sourceStartTicks <= clip.sourceStartTicks,
                      motion.sourceEndTicks >= sourceEnd, motion.sourceEndTicks <= asset.durationTicks, motion.hasValidCurve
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
            let timelineEnd = try checkedEnd(clip.timelineStartTicks, clip.timelineDurationTicks)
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
        guard asset.kind != .image,asset.kind != .subjectMatte else { throw TimelineError.captionsOnImage }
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

    /// Sets a non-destructive color grade on a forward picture clip. Nil and
    /// the exact neutral grade both clear the optional value; invalid changes
    /// leave the project untouched.
    public mutating func setColorGrade(clipID: UUID, grade: ClipColorGrade?) throws {
        try validate()
        let i = try index(clipID)
        var candidate = self
        candidate.clips[i].colorGrade = grade?.isNeutral == false ? grade : nil
        try candidate.validate()
        self = candidate
    }

    public mutating func setPictureEffect(clipID: UUID, effect: TimedPictureEffect?) throws {
        try setPictureEffects(clipID: clipID, effects: effect.map { [$0] } ?? [])
    }

    public mutating func setPictureEffects(clipID: UUID, effects: [TimedPictureEffect]) throws {
        try validate()
        guard TimedPictureEffect.acceptsStack(effects) else { throw TimelineError.invalidPictureEffect }
        var candidate = self
        let i = try index(clipID)
        candidate.clips[i].pictureEffect = effects.count == 1 ? effects[0] : nil
        candidate.clips[i].pictureEffectStack = effects.count > 1 ? effects : nil
        try candidate.validate()
        self = candidate
    }

    /// One reversible project edit, without altering the media or clip timing.
    public mutating func setChromaKey(clipID: UUID, settings: ChromaKeySettings?) throws {
        try validate()
        var candidate = self
        candidate.clips[try index(clipID)].chromaKey = settings
        try candidate.validate()
        self = candidate
    }

    /// Relocate existing picture media to the first free overlay lane at an
    /// explicit timeline tick. Never copy a soundtrack or overwrite another
    /// clip. Lane 1 remains the default audio lane; cap overlay lane growth.
    public mutating func moveVisualToOverlay(clipID: UUID, at tick: Int64) throws {
        try validate()
        let i = try index(clipID)
        let clip = clips[i]
        guard assets.first(where: { $0.id == clip.assetID })?.kind != .audio,
              !clip.reversed else { throw TimelineError.overlayUnavailable }
        let end = try checkedEnd(tick, clip.timelineDurationTicks)
        guard let lane = (2...9).first(where: { lane in
            !clips.contains { other in
                other.id != clipID && other.track == lane &&
                other.timelineStartTicks < end &&
                tick < other.timelineStartTicks + other.timelineDurationTicks
            }
        }) else { throw TimelineError.overlayUnavailable }
        var candidate = self
        candidate.clips[i].track = lane
        candidate.clips[i].timelineStartTicks = tick
        candidate.pruneTransitions()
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
        if let speed = clip.playbackSpeed {
            guard speed.alignsSourceOffset(sourceStartTicks - clip.sourceStartTicks),
                  speed.duration(forSourceTicks: sourceDurationTicks) != nil
            else { throw PlaybackSpeedError.unalignedBoundary }
        }
        guard let range = clip.timeMap?.timelineRange(forSourceRange: sourceStartTicks..<end)
        else { throw TimelineError.trimOutsideClip }
        if let plan = clip.velocityPlan {
            guard let slice = plan.slice(sourceOffsets: (sourceStartTicks - clip.sourceStartTicks)..<(end - clip.sourceStartTicks)),
                  slice.timelineDuration == range.upperBound - range.lowerBound
            else { throw PlaybackSpeedError.unalignedBoundary }
            clip.velocityPlan = slice.isUnitSpeed ? nil : slice
        }
        clip.timelineStartTicks = range.lowerBound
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
        if let speed = original.playbackSpeed, tick > original.timelineStartTicks,
           !speed.alignsTimelineOffset(tick - original.timelineStartTicks) {
            throw PlaybackSpeedError.unalignedBoundary
        }
        guard let map = original.timeMap, tick > map.timelineStart, tick < map.timelineEnd,
              let leftRange = map.sourceRange(forTimelineRange: map.timelineStart..<tick),
              let rightRange = map.sourceRange(forTimelineRange: tick..<map.timelineEnd)
        else { throw TimelineError.splitOutsideClip }
        guard !clips.contains(where: { $0.id == newID }) else { throw TimelineError.duplicateClipID }
        var left = original
        var right = original
        left.sourceStartTicks = leftRange.lowerBound
        left.sourceDurationTicks = leftRange.upperBound - leftRange.lowerBound
        right.sourceStartTicks = rightRange.lowerBound
        right.sourceDurationTicks = rightRange.upperBound - rightRange.lowerBound
        if let plan = original.velocityPlan {
            guard let split = plan.split(atTimelineOffset: tick - map.timelineStart),
                  split.left.sourceDuration == left.sourceDurationTicks,
                  split.right.sourceDuration == right.sourceDurationTicks
            else { throw PlaybackSpeedError.unalignedBoundary }
            left.velocityPlan = split.left.isUnitSpeed ? nil : split.left
            right.velocityPlan = split.right.isUnitSpeed ? nil : split.right
        }
        right.id = newID
        right.timelineStartTicks = tick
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
            trackEnd = max(trackEnd, try checkedEnd(other.timelineStartTicks, other.timelineDurationTicks))
        }
        _ = try checkedEnd(trackEnd, copy.timelineDurationTicks)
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
        guard clips[i].colorGrade == nil else { throw TimelineError.colorGradeOnReversedClip }
        guard clips[i].chromaKey == nil else { throw TimelineError.chromaKeyOnReversedClip }
        guard clips[i].motion == nil else { throw TimelineError.invalidMotion }
        guard clips[i].privacyMask == nil else { throw TimelineError.invalidPrivacyMask }
        guard clips[i].cleanPlate == nil else { throw TimelineError.invalidCleanPlate }
        guard !clips[i].hasPictureEffects else { throw TimelineError.invalidPictureEffect }
        guard clips[i].playbackSpeed == nil, clips[i].velocityPlan == nil else { throw PlaybackSpeedError.unsupportedClip }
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
