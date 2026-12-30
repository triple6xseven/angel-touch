// SPDX-License-Identifier: MIT
/// Project-wide retimed audio behavior. Keeping this in the project (not
/// a playback preference) makes undo, backups and background renders agree.
public enum TimelineAudioPitch: String, Codable, CaseIterable, Sendable {
    case preserve
    case followSpeed

    public var label: String {
        switch self {
        case .preserve: "Preserve pitch"
        case .followSpeed: "Pitch follows speed"
        }
    }
}

extension Project {
    /// A steady 1× project needs no retiming algorithm override.
    public var hasRetimedClips: Bool {
        clips.contains { clip in
            clip.playbackSpeed != nil ||
            (clip.velocityPlan?.pieces.contains { $0.sourceTicks != $0.timelineTicks } ?? false)
        }
    }
}
