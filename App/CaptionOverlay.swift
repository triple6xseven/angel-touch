import SwiftUI
import AVKit
import EditingCore

/// CaptionTimeline produces validated, chronological cues. Intervals on a
/// single track cannot overlap (the project and source both enforce that).
/// Index each track once per edit so 100 ms preview ticks need only one binary
/// search per track, not a rescan of a long transcription.
struct CaptionPreviewIndex {
    private let tracks: [[TimelineCaption]]

    init(cues: [TimelineCaption]) {
        tracks = Array(Dictionary(grouping: cues, by: \.track).values)
    }
    var isEmpty: Bool { tracks.isEmpty }

    func activeText(at tick: Int64) -> String {
        guard tick >= 0 else { return "" }
        var active: [TimelineCaption] = []
        active.reserveCapacity(tracks.count)
        for track in tracks {
            var low = 0, high = track.count
            while low < high {
                let mid = low + (high - low) / 2
                if track[mid].startTicks <= tick { low = mid + 1 }
                else { high = mid }
            }
            if low > 0 {
                let cue = track[low - 1]
                if tick - cue.startTicks < cue.durationTicks { active.append(cue) }
            }
        }
        // Keep overlap ordering and text formatting in the canonical core.
        return CaptionTimeline.activeText(at: tick, cues: active)
    }
}

/// Read the player's composition clock, not wall-clock elapsed time.
/// Seeking, pausing and replaying update the same source-projected cues.
/// This view is never part of export, and empty caption sets avoid the timer.
struct CaptionOverlay: View {
    let player: AVPlayer
    let timeline: CaptionPreviewIndex

    var body: some View {
        if !timeline.isEmpty {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let time = CMTimeConvertScale(player.currentTime(), timescale: Project.timescale,
                                              method: .roundTowardZero)
                let caption = time.isNumeric && time.value >= 0 ? timeline.activeText(at: time.value) : ""
                if !caption.isEmpty {
                    VStack {
                        Spacer(minLength: 0)
                        Text(caption)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                            .minimumScaleFactor(0.75)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 8))
                            .frame(maxWidth: 620)
                        Spacer().frame(height: 32)
                    }.padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            // Native AVPlayer controls remain interactive, including when a
            // subtitle appears exactly where the scrubber or play button lives.
            .allowsHitTesting(false)
        }
    }
}
