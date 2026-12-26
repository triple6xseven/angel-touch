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
/// This is a viewport preview of the chosen export style, not the exported
/// pixels; empty caption sets avoid the timer entirely.
struct CaptionOverlay: View {
    let player: AVPlayer
    let timeline: CaptionPreviewIndex
    let style: CaptionBurnStyle

    init(player: AVPlayer, timeline: CaptionPreviewIndex, style: CaptionBurnStyle = .classic) {
        self.player = player
        self.timeline = timeline
        self.style = style
    }

    var body: some View {
        if !timeline.isEmpty {
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let time = CMTimeConvertScale(player.currentTime(), timescale: Project.timescale,
                                              method: .roundTowardZero)
                let caption = time.isNumeric && time.value >= 0 ? timeline.activeText(at: time.value) : ""
                if !caption.isEmpty {
                    GeometryReader { proxy in
                        let video = fittedVideo(in: proxy.size, presentation: player.currentItem?.presentationSize ?? .zero)
                        let region = captionRegion(in: video)
                        if region.width > 0, region.height > 0 {
                            let size = previewFont(in: video.size)
                            // Ask SwiftUI to wrap the entire cue at each size.
                            // No lineLimit silently cuts off a spoken sentence,
                            // and the last alternative explicitly flags text
                            // which cannot fit the small live preview.
                            ViewThatFits(in: .vertical) {
                                styledCaption(caption, size: size)
                                styledCaption(caption, size: max(8, size * 0.83))
                                styledCaption(caption, size: max(7, size * 0.68))
                                styledCaption(caption, size: max(6, size * 0.54))
                                overflowNotice(caption, availableHeight: region.height)
                            }
                            .frame(width: region.width, height: region.height, alignment: .bottom)
                            .position(x: region.midX, y: region.midY)
                        }
                    }
                }
            }
            // Native AVPlayer controls remain interactive, including when a
            // subtitle appears exactly where the scrubber or play button lives.
            .allowsHitTesting(false)
        }
    }

    /// AVPlayer uses aspect-fit presentation by default. Base relative caption
    /// placement on its displayed video rectangle rather than the black bars.
    /// A presentation size may not yet be available while the item is loading;
    /// the containing viewport remains a safe, approximate fallback.
    private func fittedVideo(in viewport: CGSize, presentation: CGSize) -> CGRect {
        let width = viewport.width, height = viewport.height
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return .zero }
        guard presentation.width.isFinite, presentation.height.isFinite,
              presentation.width > 0, presentation.height > 0 else {
            return CGRect(origin: .zero, size: viewport)
        }
        let scale = min(width / presentation.width, height / presentation.height)
        let shown = CGSize(width: presentation.width * scale, height: presentation.height * scale)
        guard shown.width.isFinite, shown.height.isFinite else { return CGRect(origin: .zero, size: viewport) }
        return CGRect(x: (width - shown.width) * 0.5, y: (height - shown.height) * 0.5,
                      width: shown.width, height: shown.height)
    }

    private func captionRegion(in video: CGRect) -> CGRect {
        // Same approximate safe region as the native renderer: 90% width,
        // 6% bottom margin and at most 38% of the video height for the cue.
        let width = video.width * 0.90
        let height = video.height * 0.38
        let bottom = video.maxY - min(video.height * 0.22, max(10, video.height * 0.06))
        return CGRect(x: video.midX - width * 0.5, y: bottom - height, width: width, height: height)
    }

    private func previewFont(in video: CGSize) -> CGFloat {
        let factor: CGFloat
        switch style {
        case .classic: factor = 0.045
        case .bold: factor = 0.050
        case .minimal: factor = 0.043
        }
        // Preserve the canvas-relative hierarchy, with a modest legibility
        // floor for phone previews. The fit alternatives can shrink if needed.
        return max(11, min(34, min(video.width, video.height) * factor))
    }

    @ViewBuilder
    private func styledCaption(_ caption: String, size: CGFloat) -> some View {
        let label = Text(caption)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        switch style {
        case .classic:
            label.font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, max(4, size * 0.65))
                .padding(.vertical, max(2, size * 0.32))
                .background(Color.black.opacity(0.76), in: RoundedRectangle(cornerRadius: max(4, size * 0.4)))
        case .bold:
            label.font(.system(size: size, weight: .heavy))
                .foregroundStyle(Color(red: 1.0, green: 0.86, blue: 0.27))
                .shadow(color: .black, radius: 0.8, x: 0, y: 1)
                .padding(.horizontal, max(4, size * 0.62))
                .padding(.vertical, max(2, size * 0.32))
                .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: max(4, size * 0.38)))
        case .minimal:
            label.font(.system(size: size, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: max(0.8, size * 0.10), x: 0, y: max(0.5, size * 0.06))
                .padding(.horizontal, 2).padding(.vertical, 1)
        }
    }

    private func overflowNotice(_ caption: String, availableHeight: CGFloat) -> some View {
        Text("Caption too long\nOpen Captions review")
            .font(.system(size: max(7, min(11, availableHeight * 0.25)), weight: .medium))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .padding(4)
            .background(Color.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 4))
            .accessibilityLabel("Caption exceeds preview bounds. Full caption: \(caption)")
    }
}
