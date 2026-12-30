// SPDX-License-Identifier: MIT

/// Admission for a retimed native MP4 candidate using the authored 600 Hz
/// project clock. This is an extent check, not a decoded-content witness.
public enum RetimedExportCoverage {
    public static let containerTolerance: Int64 = 60 // existing 100 ms limit
    public static let pictureTolerance: Int64 = 20   // one 30 fps output frame
    public static let audioTolerance: Int64 = 26     // two 1024-frame AAC packets at 48 kHz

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
