import Foundation
import SwiftUI
import AVFoundation
import EditingCore

/// The timeline is an honest spatial view of the existing edit, not a second
/// edit model. Moving the playhead or picking a clip delegates to CutDesk.
@MainActor
struct TimelineWorkspace: View {
    @Environment(\.editorPalette) private var palette
    let project: Project
    let selectedID: UUID?
    let player: AVPlayer
    let seekPending: Bool
    let choose: (Clip) -> Void
    let seek: (Int64) -> Void
    var compact: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var scaledLaneHeight: CGFloat = 66
    @State private var zoom: Double = 1
    @State private var scrollPosition = ScrollPosition(idType: UUID.self, edge: .leading)
    @State private var visible = TimelineVisibleWindow(start: 0, width: 0)
    @State private var measuredWidth: Double = 0

    private let maximumZoom = 64.0
    private let rulerHeight: CGFloat = 44
    private let rowSpacing: CGFloat = 4
    private var laneHeight: CGFloat { compact ? 44 : min(118, max(58, scaledLaneHeight)) }
    private var labelWidth: CGFloat { compact ? 44 : (typeSize.isAccessibilitySize ? 74 : 62) }
    private var ordered: [Clip] {
        project.clips.sorted {
            if $0.track != $1.track { return $0.track < $1.track }
            if $0.timelineStartTicks != $1.timelineStartTicks { return $0.timelineStartTicks < $1.timelineStartTicks }
            return $0.id.uuidString < $1.id.uuidString
        }
    }
    private var duration: Int64 { project.clips.compactMap(timelineEnd).max() ?? 0 }
    private var assets: [UUID: MediaAsset] {
        Dictionary(project.assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private var lanes: [TimelineLane] {
        let groups = Dictionary(grouping: ordered, by: \.track)
        return groups.keys.sorted().map { TimelineLane(track: $0, clips: groups[$0] ?? []) }
    }

    var body: some View {
        let tracks = lanes
        VStack(alignment: .leading, spacing: 9) {
            if duration > 0, !tracks.isEmpty {
                if !compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { zoomControls; Spacer(minLength: 4); selectionMenu(tracks) }
                        VStack(alignment: .leading, spacing: 6) { zoomControls; selectionMenu(tracks) }
                    }
                }
                GeometryReader { proxy in
                    let width = max(1, Double(proxy.size.width - labelWidth))
                    if let viewport = TimelineViewport(durationTicks: duration, viewportWidth: width, zoom: zoom) {
                        HStack(alignment: .top, spacing: 0) {
                            trackLabels(tracks)
                                .frame(width: labelWidth)
                            strip(viewport, tracks: tracks)
                                .onAppear { measuredWidth = width }
                                .onChange(of: width) { _, value in measuredWidth = value }
                        }
                    } else {
                        Text("Timeline cannot fit this viewport.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(height: rulerHeight + CGFloat(tracks.count) * (laneHeight + rowSpacing))
                .background(palette.ground, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.hairline) }
                if !compact {
                    Text("Tap the ruler to seek. Select clip includes narrow segments.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Add a clip to begin editing the timeline.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            }
        }
        .onChange(of: selectedID) { _, id in
            if let id, let clip = project.clips.first(where: { $0.id == id }) { reveal(clip) }
        }
        .onChange(of: duration) { _, newLength in
            if newLength <= 0 { setZoom(1) }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 4) {
            Button { setZoom(max(1, zoom / 2)) } label: {
                Image(systemName: "minus.magnifyingglass").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(zoom <= 1).accessibilityLabel("Zoom out")
            Button { setZoom(1) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.left.and.right")
                    Text("Fit").font(.caption.weight(.medium))
                    Text(zoom == 1 ? "1×" : "\(Int(zoom))×")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }.padding(.horizontal, 7).frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Fit timeline").accessibilityValue("\(Int(zoom)) times zoom")
            Button { setZoom(min(maximumZoom, zoom * 2)) } label: {
                Image(systemName: "plus.magnifyingglass").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .disabled(zoom >= maximumZoom).accessibilityLabel("Zoom in")
        }
        .buttonStyle(.plain)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
        .fixedSize(horizontal: true, vertical: false)
    }

    private func selectionMenu(_ tracks: [TimelineLane]) -> some View {
        let byID = assets
        return Menu {
            ForEach(tracks) { lane in
                Section("Track \(lane.track)") {
                    ForEach(lane.clips) { clip in
                        Button {
                            choose(clip)
                            reveal(clip)
                        } label: {
                            Label("\(byID[clip.assetID]?.filename ?? "Clip") · \(workspaceTime(clip.timelineStartTicks)) · \(workspaceTime(clip.timelineDurationTicks, details: true))",
                                  systemImage: clip.id == selectedID ? "checkmark.circle.fill" : mediaSymbol(byID[clip.assetID]))
                        }
                    }
                }
            }
        } label: {
            if compact {
                Image(systemName: "list.bullet.rectangle")
                    .font(.caption.weight(.semibold)).frame(width: 44, height: 44)
                    .accessibilityLabel("Select clip")
            } else {
                Label("Select clip", systemImage: "list.bullet.rectangle")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).frame(minHeight: 44)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .disabled(seekPending)
        .accessibilityHint("Includes every clip, even those too narrow to tap in the timeline")
    }

    private func setZoom(_ value: Double) {
        let next = min(maximumZoom, max(1, value))
        guard next != zoom || next == 1 else { return }
        let oldViewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: zoom)
        let newViewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: next)
        let tick = oldViewport?.tick(atX: visible.start + measuredWidth * 0.5) ?? 0
        let target = next == 1 ? 0 : max(0, min((newViewport?.contentWidth ?? 0) - measuredWidth,
                                                     (newViewport?.x(forTick: tick) ?? 0) - measuredWidth * 0.5))
        motion {
            zoom = next
            scrollPosition.scrollTo(x: CGFloat(target))
        }
    }

    private func reveal(_ clip: Clip) {
        guard let viewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: zoom),
              let end = timelineEnd(clip) else { return }
        let start = viewport.x(forTick: clip.timelineStartTicks)
        let right = viewport.x(forTick: end)
        // If a wide clip is already partly visible, let the user keep their
        // scroll position. Offscreen selections (including menu picks) reveal
        // the actual clip start, not a fake min-width tile.
        guard right <= visible.start || start >= visible.start + measuredWidth else { return }
        let target = max(0, min(viewport.contentWidth - measuredWidth, start - 12))
        motion { scrollPosition.scrollTo(x: CGFloat(target)) }
    }

    private func motion(_ changes: () -> Void) {
        if reduceMotion { changes() } else { withAnimation(.easeInOut(duration: 0.18)) { changes() } }
    }

    private func trackLabels(_ tracks: [TimelineLane]) -> some View {
        let byID = assets
        return VStack(spacing: rowSpacing) {
            if compact {
                selectionMenu(tracks).frame(height: rulerHeight)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                    Text("Time").lineLimit(1).minimumScaleFactor(0.65)
                }
                .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                .frame(height: rulerHeight)
            }
            ForEach(tracks) { lane in
                let kinds = Set(lane.clips.compactMap { byID[$0.assetID]?.kind.rawValue })
                VStack(spacing: 4) {
                    Image(systemName: kinds == ["audio"] ? "waveform" : kinds == ["image"] ? "photo" : "rectangle.stack")
                        .foregroundStyle(kinds == ["audio"] ? palette.lavender : palette.mint)
                    Text("T\(lane.track)").font(.caption2.monospacedDigit().weight(.medium))
                        .lineLimit(1).minimumScaleFactor(0.5)
                    if !compact {
                        Text(kinds == ["audio"] ? "Audio" : kinds == ["image"] ? "Still" : kinds == ["video"] ? "Video" : "Mixed")
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }
                }
                .frame(maxWidth: .infinity).frame(height: laneHeight)
                .accessibilityElement(children: .ignore).accessibilityLabel("Track \(lane.track)")
            }
        }
        .font(.caption)
        .background(palette.panel)
        .overlay(alignment: .trailing) { Rectangle().fill(palette.hairline).frame(width: 1) }
    }

    private func strip(_ viewport: TimelineViewport, tracks: [TimelineLane]) -> some View {
        // Round visibility updates to 24pt and overscan slightly. The ruler's
        // Canvas and thumbnails are bounded to the live viewport, not a large
        // zoomed timeline. True clip positions are independent of this culling.
        let reported = visible.width > 0 ? visible : TimelineVisibleWindow(start: 0, width: viewport.viewportWidth + 24)
        // A fit/rotation can shrink content before the next scroll callback.
        // Clamp the old report to the new legal offset rather than rendering
        // an empty offscreen window during that transition.
        let window = TimelineVisibleWindow(start: min(reported.start, max(0, viewport.contentWidth - viewport.viewportWidth)),
                                           width: viewport.viewportWidth + 24)
        let lower = max(0, min(viewport.contentWidth, window.start - 32))
        let upper = max(lower, min(viewport.contentWidth, window.start + window.width + 32))
        let byID = assets
        let visibleClips = tracks.flatMap(\.clips).filter { clip in
            guard let end = timelineEnd(clip) else { return false }
            return viewport.x(forTick: end) > lower && viewport.x(forTick: clip.timelineStartTicks) < upper
        }
        // At most four visible visual clip starts may request a thumbnail,
        // including the selected clip preferentially. Exclude tiles whose
        // image slot is offscreen, even when the long clip itself is visible.
        // The quantized scroll offset may lag by up to 24pt, so use a conservative
        // intersection instead of consuming decode budget on overscanned tiles.
        let thumbnailLeft = window.start + (visible.width > 0 ? 24 : 0)
        let thumbnailRight = min(viewport.contentWidth, window.start + viewport.viewportWidth)
        let thumbnailIDs = Set((compact ? [Clip]() : visibleClips).filter { clip in
            guard let asset = byID[clip.assetID], asset.kind != .audio, let end = timelineEnd(clip) else { return false }
            let start = viewport.x(forTick: clip.timelineStartTicks)
            return viewport.x(forTick: end) - start >= 132 && start + 56 > thumbnailLeft && start < thumbnailRight
        }.sorted { a, b in
            let aSelected = a.id == selectedID, bSelected = b.id == selectedID
            if aSelected != bSelected { return aSelected }
            if a.track != b.track { return a.track < b.track }
            return a.timelineStartTicks < b.timelineStartTicks
        }.prefix(4).map(\.id))
        let visibleIDs = Set(visibleClips.map(\.id))
        let height = rulerHeight + CGFloat(tracks.count) * (laneHeight + rowSpacing)

        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: rowSpacing) {
                ruler(viewport, lower: lower, upper: upper)
                ForEach(tracks) { lane in
                    laneRow(lane, viewport: viewport, lower: lower, upper: upper, visibleIDs: visibleIDs,
                            thumbnailIDs: thumbnailIDs, byID: byID)
                }
            }
            .frame(width: CGFloat(viewport.contentWidth), height: height, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                TimelinePlayhead(player: player, viewport: viewport, height: height, seekPending: seekPending)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .scrollPosition($scrollPosition)
        .scrollIndicators(.visible)
        .onScrollGeometryChange(for: TimelineVisibleWindow.self) { geometry in
            let start = max(0, Double(geometry.visibleRect.minX))
            let snapped = (start / 24).rounded(.down) * 24
            return TimelineVisibleWindow(start: snapped, width: max(0, Double(geometry.containerSize.width)) + 24)
        } action: { _, value in
            visible = value
        }
    }

    private func ruler(_ viewport: TimelineViewport, lower: Double, upper: Double) -> some View {
        ZStack(alignment: .topLeading) {
            palette.panel
            TimelineRulerCanvas(viewport: viewport, lower: lower, upper: upper)
                .frame(width: CGFloat(max(0, upper - lower)), height: rulerHeight)
                .offset(x: CGFloat(lower))
                .allowsHitTesting(false)
        }
        .frame(width: CGFloat(viewport.contentWidth), height: rulerHeight)
        .contentShape(Rectangle())
        // Location tap, not a competing DragGesture, leaves normal scroll and
        // parent vertical scrolling intact. Callback owns actual AVPlayer seek.
        .onTapGesture(count: 1, coordinateSpace: .local) { point in
            guard !seekPending else { return }
            seek(viewport.tick(atX: Double(point.x)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Timeline ruler")
        .accessibilityHint("Swipe up or down to move the playhead by one second")
        .accessibilityAdjustableAction { direction in
            guard !seekPending else { return }
            let tick = workspaceTick(player.currentTime(), duration: viewport.durationTicks)
            let step = Int64(Project.timescale)
            switch direction {
            case .increment:
                let (next, overflow) = tick.addingReportingOverflow(step)
                seek(overflow ? viewport.durationTicks : min(viewport.durationTicks, next))
            case .decrement:
                seek(max(0, tick - step))
            @unknown default: break
            }
        }
    }

    private func laneRow(_ lane: TimelineLane, viewport: TimelineViewport, lower: Double, upper: Double,
                         visibleIDs: Set<UUID>, thumbnailIDs: Set<UUID>, byID: [UUID: MediaAsset]) -> some View {
        let gaps = laneGaps(lane, duration: viewport.durationTicks)
        return ZStack(alignment: .topLeading) {
            palette.ground.opacity(0.94)
            ForEach(gaps) { gap in
                let left = max(lower, viewport.x(forTick: gap.start))
                let right = min(upper, viewport.x(forTick: gap.end))
                if right > left {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(palette.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                        if right - left >= 48 {
                            Text("GAP").font(.caption2.monospaced()).tracking(1).foregroundStyle(Color.secondary.opacity(0.7))
                                .lineLimit(1).minimumScaleFactor(0.5)
                        }
                    }
                    .frame(width: CGFloat(right - left), height: laneHeight - 8)
                    .offset(x: CGFloat(left), y: 4)
                    .accessibilityHidden(true)
                }
            }
            ForEach(lane.clips.filter { visibleIDs.contains($0.id) }) { clip in
                if let end = timelineEnd(clip) {
                    let x = viewport.x(forTick: clip.timelineStartTicks)
                    let width = max(0, viewport.x(forTick: end) - x)
                    if width > 0 {
                        clipBlock(clip, asset: byID[clip.assetID], width: CGFloat(width), thumbnail: thumbnailIDs.contains(clip.id))
                            .frame(width: CGFloat(width), height: laneHeight)
                            .offset(x: CGFloat(x))
                    }
                }
            }
        }
        .frame(width: CGFloat(viewport.contentWidth), height: laneHeight)
    }

    @ViewBuilder
    private func clipBlock(_ clip: Clip, asset: MediaAsset?, width: CGFloat, thumbnail: Bool) -> some View {
        let selected = clip.id == selectedID
        let accent = asset?.kind == .audio ? palette.lavender : palette.mint
        let block = TimelineClipBlock(clip: clip, asset: asset, selected: selected, accent: accent,
                                      width: width, height: laneHeight, thumbnail: thumbnail)
        if width >= 44 {
            Button { choose(clip) } label: { block }
                .buttonStyle(.plain)
                .disabled(seekPending)
                .accessibilityLabel("\(asset?.filename ?? "Clip"), track \(clip.track), start \(workspaceTime(clip.timelineStartTicks)), duration \(workspaceTime(clip.timelineDurationTicks, details: true))")
                .accessibilityIdentifier("timeline.clip." + clip.id.uuidString)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityHint("Select clip and move playhead to its start")
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selected)
        } else {
            // Exact narrow interval is also tappable. Do not inflate into
            // neighboring clips; the list remains a 44pt accessibility fallback.
            block.contentShape(Rectangle()).onTapGesture {
                if !seekPending { choose(clip) }
            }.accessibilityHidden(true)
        }
    }
}

private struct TimelineVisibleWindow: Equatable {
    let start: Double
    let width: Double
}

private struct TimelineLane: Identifiable {
    let track: Int
    let clips: [Clip]
    var id: Int { track }
}

private struct TimelineGap: Identifiable {
    let start: Int64
    let end: Int64
    var id: Int64 { start }
}

private func timelineEnd(_ clip: Clip) -> Int64? {
    return clip.timeMap?.timelineEnd
}

private func laneGaps(_ lane: TimelineLane, duration: Int64) -> [TimelineGap] {
    var cursor: Int64 = 0
    var gaps: [TimelineGap] = []
    for clip in lane.clips {
        guard let end = timelineEnd(clip) else { continue }
        if clip.timelineStartTicks > cursor { gaps.append(.init(start: cursor, end: clip.timelineStartTicks)) }
        cursor = max(cursor, end)
    }
    if cursor < duration { gaps.append(.init(start: cursor, end: duration)) }
    return gaps
}

private func mediaSymbol(_ asset: MediaAsset?) -> String {
    switch asset?.kind {
    case .audio: return "waveform"
    case .image: return "photo"
    default: return "film"
    }
}

private func workspaceTick(_ time: CMTime, duration: Int64) -> Int64 {
    guard time.isNumeric else { return 0 }
    let scaled = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundTowardZero)
    guard scaled.isNumeric else { return 0 }
    return min(duration, max(0, scaled.value))
}

private func workspaceTime(_ ticks: Int64, details: Bool = false) -> String {
    let value = max(0, ticks)
    let scale = Int64(Project.timescale)
    let seconds = value / scale
    let milliseconds = (value % scale) * 1000 / scale
    let whole = String(format: "%lld:%02lld", seconds / 60, seconds % 60)
    return details || milliseconds > 0 ? whole + String(format: ".%03lld", milliseconds) : whole
}

private struct TimelineRulerCanvas: View {
    @Environment(\.editorPalette) private var palette
    let viewport: TimelineViewport
    let lower: Double
    let upper: Double

    var body: some View {
        Canvas { context, size in
            let marks = viewport.rulerMarks(visibleStartX: lower, visibleWidth: max(0, upper - lower))
            var rule = Path()
            rule.move(to: CGPoint(x: 0, y: size.height - 1))
            rule.addLine(to: CGPoint(x: size.width, y: size.height - 1))
            for tick in marks {
                let x = CGFloat(viewport.x(forTick: tick) - lower)
                rule.move(to: CGPoint(x: x, y: size.height - 11))
                rule.addLine(to: CGPoint(x: x, y: size.height - 1))
                let text = Text(workspaceTime(tick)).font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                context.draw(text, at: CGPoint(x: x + 3, y: 5), anchor: .topLeading)
            }
            context.stroke(rule, with: .color(palette.hairline), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }
}

private struct TimelineClipBlock: View {
    let clip: Clip
    let asset: MediaAsset?
    let selected: Bool
    let accent: Color
    let width: CGFloat
    let height: CGFloat
    let thumbnail: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: min(6, width / 2))
                .fill(accent.opacity(selected ? 0.26 : 0.12))
            if width >= 44 {
                HStack(alignment: .center, spacing: 6) {
                    if thumbnail, let asset, asset.kind != .audio {
                        TimelineThumbnailView(asset: asset, sourceTick: firstSourceTick)
                            .frame(width: 49, height: max(26, height - 14))
                            .clipped().clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(alignment: .bottomTrailing) {
                                if clip.motion != nil {
                                    Image(systemName: "arrow.up.left.and.down.right")
                                        .font(.system(size: 10, weight: .bold)).foregroundStyle(accent)
                                        .padding(4).background(.black.opacity(0.75), in: Circle()).padding(2)
                                }
                            }
                            .accessibilityHidden(true)
                    } else if width >= 62 {
                        Image(systemName: mediaSymbol(asset)).font(.caption.weight(.medium))
                            .foregroundStyle(accent)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(asset?.filename ?? "Clip").font(.caption2.weight(.semibold)).lineLimit(1)
                            .foregroundStyle(.primary)
                        Text(workspaceTime(clip.timelineDurationTicks, details: true))
                            .font(.caption2.monospacedDigit()).lineLimit(1).foregroundStyle(accent)
                        if clip.reversed, width >= 90, height >= 58 {
                            Image(systemName: "arrow.left.arrow.right").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, width >= 62 ? 7 : 4)
                .padding(.vertical, 4)
                .clipped()
            }
            // The stroke stays inside the true duration's rectangle.
            RoundedRectangle(cornerRadius: min(6, width / 2))
                .strokeBorder(accent.opacity(selected ? 1 : 0.42), lineWidth: min(width, selected ? 2 : 1))
        }
        .frame(width: width, height: height, alignment: .leading)
        .clipped()
        .contentShape(Rectangle())
    }

    private var firstSourceTick: Int64 {
        clip.timeMap?.sourceSample(atTimelineTick: clip.timelineStartTicks) ?? clip.sourceStartTicks
    }
}

/// The only time-driven subview. TimelineView recomputes this one line/readout
/// at a modest rate; clip/thumbnail views and the parent editor don't update
/// at the player's frame rate.
private struct TimelinePlayhead: View {
    let player: AVPlayer
    let viewport: TimelineViewport
    let height: CGFloat
    let seekPending: Bool
    private let coral = Color(red: 1.0, green: 0.44, blue: 0.37)

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 12.0)) { _ in
            let tick = workspaceTick(player.currentTime(), duration: viewport.durationTicks)
            let width = CGFloat(viewport.contentWidth)
            let x = max(0, min(width - 1, CGFloat(viewport.x(forTick: tick))))
            let capsuleWidth = min(82, width)
            let labelX = max(0, min(width - capsuleWidth, x - capsuleWidth * 0.5))
            ZStack(alignment: .topLeading) {
                Rectangle().fill(coral.opacity(seekPending ? 0.55 : 1))
                    .frame(width: 1.5, height: height)
                    .offset(x: x)
                Text(seekPending ? "Seeking" : workspaceTime(tick, details: true))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .foregroundStyle(.black)
                    .frame(width: capsuleWidth, height: 17)
                    .background(coral, in: RoundedRectangle(cornerRadius: 4))
                    .offset(x: labelX, y: 20)
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .clipped()
        }
    }
}
