// SPDX-License-Identifier: MIT
import Foundation

/// Identity clock for a derived source thumbnail, not for editing, playback
/// or export. A still's duration is virtual; all admitted ticks have the same
/// primary image. Video requests retain their exact original tick.
public enum ThumbnailSourceClock {
    public static func cacheTick(kind: MediaAsset.Kind, durationTicks: Int64, requestedTick: Int64) -> Int64? {
        guard requestedTick>=0, requestedTick<durationTicks else{return nil}
        switch kind {
        case .audio, .subjectMatte: return nil
        case .image: return 0
        case .video: return requestedTick
        }
    }
}
