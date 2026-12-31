// SPDX-License-Identifier: MIT

/// Read-only facts from the selected project clip, not media probe results.
/// Keeps the inspector on the canonical editing clock and never estimates
/// a decoder capability, a source audio track, or an AI confidence.
public struct VisionClipFacts: Equatable, Sendable {
    public enum Rate: Equatable, Sendable {
        case unit
        case reverse
        case constant(PlaybackSpeed)
        case variable(sections: Int)
    }

    public let source: Range<Int64>
    public let timeline: Range<Int64>
    public let rate: Rate
    public let grade: ClipColorGrade?
    public let envelope: ClipAudioEnvelope?
    public let effectStyles: [TimedPictureEffect.Style]
    public let storedCueCount: Int?
    public let primaryRegion: UnitRegion
    public let cameraFraction: Double?

    public init?(clip: Clip, asset: MediaAsset) {
        guard clip.assetID == asset.id, let map = clip.timeMap,
              map.sourceStart >= 0, map.sourceEnd <= asset.durationTicks else { return nil }
        source = map.sourceStart..<map.sourceEnd
        timeline = map.timelineStart..<map.timelineEnd
        if map.reversed { rate = .reverse }
        else if let plan = clip.velocityPlan { rate = .variable(sections: plan.pieces.count) }
        else if let speed = clip.playbackSpeed { rate = .constant(speed) }
        else { rate = .unit }
        grade = asset.kind == .audio ? nil : clip.colorGrade ?? .neutral
        envelope = clip.audioEnvelope
        effectStyles = clip.pictureEffects.map(\.style)
        // Nil (no stored result) and zero (explicit empty result) remain distinct.
        storedCueCount = asset.captionCues?.count
        primaryRegion = clip.visualLayout?.primary ?? .full
        cameraFraction = clip.visualLayout?.webcam == nil ? nil : clip.visualLayout?.cameraFraction
    }
}
