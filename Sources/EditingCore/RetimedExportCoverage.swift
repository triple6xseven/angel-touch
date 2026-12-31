// SPDX-License-Identifier: MIT

/// Admission for a retimed native MP4 candidate using the authored 600 Hz
/// project clock. This is an extent check, not a decoded-content witness.
public enum RetimedExportCoverage {
    public static let containerTolerance: Int64 = 60 // existing 100 ms limit
    public static let pictureTolerance: Int64 = 20   // one 30 fps output frame
    public static let audioTolerance: Int64 = 26     // two 1024-frame AAC packets at 48 kHz

    /// Native AVAssetExportSession returned AVFoundationErrorDomain -11821
    /// (Cannot Decode) on a qualified scaled-picture/audio graph in Build 284.
    /// Only this error and a short UHD-or-smaller graph may use the alternate
    /// source renderer. A failed alternative never becomes a published movie.
    public static func permitsDecodeRecovery(domain: String, code: Int,
                                              durationTicks: Int64, hasScaledPicture: Bool,
                                              hasAudio: Bool, withinUHD: Bool) -> Bool {
        domain == "AVFoundationErrorDomain" && code == -11821 &&
            hasScaledPicture && hasAudio && withinUHD &&
            (1...Int64(Project.timescale) * 60).contains(durationTicks)
    }

    /// Only a contiguous, whole-frame PCM packet straddling the authored
    /// endpoint may be shortened. Never synthesize or reposition samples.
    public static func terminalPCMFrameCount(startFrame: Int64, packetFrames: Int,
                                             previousEndFrame: Int64?, endFrame: Int64) -> Int? {
        guard startFrame >= 0, endFrame > startFrame, packetFrames > 0,
              previousEndFrame.map({ $0 == startFrame }) ?? (startFrame == 0),
              let count = Int(exactly: endFrame - startFrame),
              count > 0, count < packetFrames else { return nil }
        return count
    }

    public static func accepts(duration: Int64, container: Int64, pictureEnd: Int64,
                               expectedAudioEnd: Int64?, audioEnd: Int64?) -> Bool {
        guard duration > 0, duration <= CaptionBurnPlan.maximumDurationTicks,
              container > 0, pictureEnd > 0,
              container >= duration-containerTolerance, container <= duration+containerTolerance,
              pictureEnd >= duration-pictureTolerance, pictureEnd <= duration+pictureTolerance
        else { return false }
        switch (expectedAudioEnd,audioEnd) {
        case (nil,nil): return true
        case let (expected?,actual?):
            return expected > 0 && expected <= duration && actual > 0 &&
                actual >= expected-audioTolerance && actual <= duration+audioTolerance
        default: return false
        }
    }
}
