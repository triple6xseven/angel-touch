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
    var editsLocked: Bool = false
    var trimEdge: (DirectTrimPlan, Int64) -> Void = { _, _ in }
    var clipAction: (Clip, TimelineClipAction) -> Void = { _, _ in }
    var moveClip: (DirectMovePlan, DirectMovePlan.Placement) -> Void = { _, _ in }
    @AppStorage("angel.timeline.magnet.v1") private var trimMagnet = true
    @State private var trimmingEdge = false
    @State private var movingTrack: Int?
    @State private var contextClipID: UUID?
    @State private var adjustmentsOpen=false
    @State private var selectedActionsOpen=false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var scaledLaneHeight: CGFloat = 66
    @State private var zoom: Double = 1
    @State private var scrollPosition = ScrollPosition(idType: UUID.self, edge: .leading)
    @State private var visible = TimelineVisibleWindow(start: 0, width: 0)
    @State private var measuredWidth: Double = 0

    @State private var showList = false
    @State private var showGaps = false
    @State private var contextGap: String?
    @State private var pinchOrigin: (Double, (Int64, Double))?
    @GestureState private var pinching = false
    @StateObject private var cache = TimelineIndexCache()

    private var index: TimelinePresentationIndex { cache.value(for: project) }
    private var duration: Int64 { index.duration }
    private let maximumZoom = TimelineNavigationPlan.maximumZoom
    private let rulerHeight: CGFloat = 44
    private let rowSpacing: CGFloat = 4
    private var laneHeight: CGFloat { compact ? 44 : min(118, max(58, scaledLaneHeight)) }
    private var labelWidth: CGFloat { compact ? 44 : (typeSize.isAccessibilitySize ? 74 : 62) }
    var body: some View {
        let tracks = index.lanes
        VStack(alignment: .leading, spacing: compact ? 3 : 9) {
            if duration > 0, !tracks.isEmpty {
                controls
                GeometryReader { proxy in
                    let width = max(1, Double(proxy.size.width - labelWidth))
                    if let viewport = TimelineViewport(durationTicks: duration, viewportWidth: width, zoom: zoom) {
                        HStack(alignment: .top, spacing: 0) {
                            trackLabels(tracks)
                                .frame(width: labelWidth)
                            strip(viewport, tracks: tracks)
                                .onAppear { measuredWidth = width }
                                .onChange(of: width) { _, value in
                                    let prior = anchor(width: measuredWidth)
                                    measuredWidth = value
                                    setZoom(zoom, pin: prior, animated: false)
                                }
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
                    Text("Pinch to zoom. Tap a clip to select, hold and drag to move; tap it again for actions.")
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
            contextClipID = nil; contextGap = nil; selectedActionsOpen = false; adjustmentsOpen = false
            if let id, let entry = index[id] { reveal(entry) }
        }
        .onChange(of: duration) { _, newLength in
            if newLength <= 0 { setZoom(1) }
        }
        .onChange(of: pinching) { _, active in if !active { pinchOrigin = nil } }
    }

    private var selectedEntry: TimelinePresentationIndex.Entry? {
        selectedID.flatMap { index[$0] }
    }

    private var playhead: Int64 { workspaceTick(player.currentTime(), duration: duration) }

    private var controls: some View {
        HStack(spacing: 2) {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    tool("list.bullet.rectangle", "Clips and gaps", "list") {
                        showGaps = false
                        showList = true
                    }
                    adjustmentButton
                    Button {selectedActionsOpen=true} label:{
                        Image(systemName:"ellipsis.circle").font(.callout.weight(.medium))
                            .frame(width:44,height:44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("Selected clip actions")
                        .accessibilityIdentifier("timeline.selected.actions")
                        .disabled(selectedEntry==nil)
                        .popover(isPresented:$selectedActionsOpen) {
                            if let entry=selectedEntry {
                                clipActionsPanel(entry.clip)
                            }
                        }
                    if let entry=selectedEntry,
                       let viewport=TimelineViewport(durationTicks:duration,viewportWidth:measuredWidth,zoom:zoom),
                       !TimelineControlGeometry.inlineTrimHandles(width:viewport.x(forTick:entry.range.upperBound)-viewport.x(forTick:entry.range.lowerBound)),
                       let leading=DirectTrimPlan(project:project,clipID:entry.id,edge:.leading),
                       let trailing=DirectTrimPlan(project:project,clipID:entry.id,edge:.trailing) {
                        directHandle(leading,viewport:viewport,rail:true).frame(width:44,height:44)
                        directHandle(trailing,viewport:viewport,rail:true).frame(width:44,height:44)
                    }
                    tool("minus.magnifyingglass", "Zoom out", "zoomOut", disabled: zoom <= 1) {
                        setZoom(zoom / 2)
                    }
                    Button { setZoom(1) } label: {
                        HStack(spacing: 4) {
                            Text("Fit").font(.caption.weight(.semibold))
                            Text(scaleLabel).font(.caption2.monospacedDigit()).foregroundStyle(palette.mint)
                        }.padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Fit timeline").accessibilityValue(Text(scaleLabel))
                    .accessibilityIdentifier("timeline.fit")
                    tool("plus.magnifyingglass", "Zoom in", "zoomIn", disabled: zoom >= maximumZoom) {
                        setZoom(zoom * 2)
                    }
                    tool("scope", "Fit selected clip", "focus", disabled: selectedEntry == nil) {
                        if let range = selectedEntry?.range {
                            setZoom(TimelineNavigationPlan.focus(range, duration: duration),
                                    pin: (range.lowerBound, 0))
                        }
                    }
                    tool(trimMagnet ? "magnet.fill" : "magnet", "Magnetic trim", "trimMagnet") {
                        trimMagnet.toggle()
                    }
                    Divider().frame(height: 22)
                    Group {
                        tool("backward.end.fill", "Previous cut", "previous") { moveCut(false) }
                        tool("arrow.left.to.line", "Start of selected clip", "start", disabled: selectedEntry == nil) {
                            if let entry = selectedEntry { jump(entry.range.lowerBound) }
                        }
                        tool("arrow.right.to.line", "End of selected clip", "end", disabled: selectedEntry == nil) {
                            if let entry = selectedEntry { jump(entry.range.upperBound) }
                        }
                        tool("forward.end.fill", "Next cut", "next") { moveCut(true) }
                        Divider().frame(height: 22)
                        tool("chevron.left", "Previous composition step, 1/30 second", "back") { step(false) }
                        Text("1/30 s").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        tool("chevron.right", "Next composition step, 1/30 second", "forward") { step(true) }
                    }.disabled(seekPending)
                }
                .buttonStyle(.plain)
            }
            .scrollIndicators(.hidden)
            if measuredWidth >= 325 {
                overview.frame(width: min(164, max(80, measuredWidth * 0.18)))
            }
        }
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
        .sheet(isPresented: $showList) { browser }
    }

    private var scaleLabel: String {
        zoom.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func tool(_ symbol: String, _ label: LocalizedStringKey, _ key: String, disabled: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.medium))
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .disabled(disabled)
        .accessibilityLabel(label)
        .accessibilityIdentifier("timeline." + key)
    }

    private var adjustmentButton:some View {
        let count=selectedEntry?.adjustments.count ?? 0
        return Button {adjustmentsOpen=true} label:{
            VStack(spacing:1){
                Image(systemName:"slider.horizontal.3").font(.caption.weight(.semibold))
                Text(count.formatted()).font(.caption2.monospacedDigit().weight(.medium))
            }.foregroundStyle(count>0 ? palette.mint : Color.secondary)
                .frame(width:44,height:44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .disabled(selectedEntry==nil)
            .accessibilityLabel("Applied edits")
            .accessibilityValue(Text(count.formatted()))
            .accessibilityIdentifier("timeline.adjustments")
            .popover(isPresented:$adjustmentsOpen) {
                ScrollView {
                    VStack(alignment:.leading,spacing:8) {
                        if let entry=selectedEntry {
                            Text(index.assets[entry.clip.assetID]?.filename ?? "Clip").font(.headline).lineLimit(2)
                            Text("Applied edits · \(entry.adjustments.count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if entry.adjustments.isEmpty {
                                Text("No editable effects or adjustments").font(.subheadline)
                            } else {
                                ForEach(Array(entry.adjustments.enumerated()),id:\.offset){item in
                                    Label(adjustmentTitle(item.element),systemImage:"checkmark.circle.fill")
                                        .font(.subheadline).foregroundStyle(palette.mint)
                                }
                            }
                            Text("Only editable clip settings are counted. Effects already baked into imported media are not included.")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        Button("Done"){adjustmentsOpen=false}
                            .frame(maxWidth:.infinity,minHeight:44)
                    }.padding(12)
                }.frame(width:260).frame(maxHeight:320)
                    .presentationCompactAdaptation(.popover)
                    .accessibilityIdentifier("timeline.adjustments.panel")
            }
    }

    private func adjustmentTitle(_ edit:ClipAdjustment)->LocalizedStringKey {
        switch edit {
        case .trim:return "Trim"
        case .crop:return "Crop"
        case .multiView:return "MultiView"
        case .colorGrade:return "Color grade"
        case .chromaKey:return "Green screen"
        case .cameraMotion:return "Motion"
        case .privacyMask:return "Privacy mask"
        case .backgroundRepair:return "Background repair"
        case .subjectCutout:return "Subject cutout"
        case .audioMix:return "Audio mix"
        case .speed:return "Speed"
        case .velocity:return "Velocity"
        case .reverse:return "Reverse"
        case .transitionIn:return "Incoming transition"
        case .transitionOut:return "Outgoing transition"
        case .picture(let style):
            switch style {
            case .cinematicGlow:return "Cinematic glow"
            case .rgbSplit:return "RGB split"
            case .cameraShake:return "Camera shake"
            case .cameraMotionBlur:return "Camera motion blur"
            case .filmGrain:return "Film grain"
            case .lensVignette:return "Lens vignette"
            case .tiltShift:return "Tilt shift"
            }
        }
    }

    private var browser: some View {
        let movePlan = selectedID.flatMap { DirectMovePlan(project: project, clipID: $0) }
        return NavigationStack {
            List {
                Picker("Navigate", selection: $showGaps) {
                    Text("Clips").tag(false)
                    Text("Gaps").tag(true)
                }.pickerStyle(.segmented)
                if showGaps && index.lanes.allSatisfy({ $0.gaps.isEmpty }) {
                    Text("No empty intervals on these tracks.")
                }
                ForEach(index.lanes) { lane in
                    if !showGaps || !lane.gaps.isEmpty {
                        Section("Track \(lane.track)") {
                            if showGaps {
                                ForEach(lane.gaps) { gap in
                                    VStack(alignment:.leading,spacing:4) {
                                        Label(intervalLabel(gap.range), systemImage: "rectangle.dashed")
                                            .font(.subheadline.monospacedDigit())
                                        gapCommands(gap.range,track:lane.track,plan:movePlan)
                                    }.buttonStyle(.borderless).accessibilityIdentifier("timeline.gap.\(lane.track).\(gap.id)")
                                }
                            } else {
                                ForEach(lane.entries) { entry in
                                    pickButton(entry)
                                }
                            }
                        }
                        .disabled(seekPending)
                    }
                }
            }
            .navigationTitle("Clips and gaps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { showList = false } }
        }
        .presentationDetents([.large])
    }

    @ViewBuilder private func gapCommands(_ gap:Range<Int64>,track:Int,plan:DirectMovePlan?) -> some View {
        let placement=plan?.placement(inGap:gap,track:track)
        if let plan,let placement {
            Button {
                contextGap=nil;showList=false
                moveClip(plan,placement)
            } label:{
                Label("Move selected clip here",systemImage:"arrow.down.to.line")
                    .frame(maxWidth:.infinity,minHeight:44,alignment:.leading).contentShape(Rectangle())
            }.disabled(editsLocked || seekPending)
        } else {
            Text(LocalizedStringKey(plan == nil ? "Select a clip first." : "Selected clip does not fit this gap."))
                .font(.caption).foregroundStyle(.secondary)
        }
        Button {
            contextGap=nil;showList=false
            jump(gap.lowerBound)
        } label:{
            Label("Go to gap start",systemImage:"location").frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
        }.disabled(seekPending)
    }

    private func pickButton(_ entry: TimelinePresentationIndex.Entry) -> some View {
        let asset = index.assets[entry.clip.assetID]
        return Button {
            showList = false
            select(entry.clip)
            reveal(entry)
        } label: {
            HStack {
                Image(systemName: entry.id == selectedID ? "checkmark.circle.fill" : mediaSymbol(asset))
                VStack(alignment: .leading) {
                    Text(asset?.filename ?? "Clip").lineLimit(2)
                    Text(intervalLabel(entry.range)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength:4)
                Text("Edits \(entry.adjustments.count)").font(.caption2.monospacedDigit())
                    .foregroundStyle(entry.adjustments.isEmpty ? Color.secondary : palette.mint)
            }.frame(minHeight: 44)
        }
        .accessibilityIdentifier("timeline.pick.\(entry.range.lowerBound)")
    }

    private func intervalLabel(_ range: Range<Int64>) -> String {
        workspaceTime(range.lowerBound, details: true) + " – " + workspaceTime(range.upperBound, details: true)
    }

    private func select(_ clip: Clip) {
        guard !seekPending else { return }
        choose(clip)
    }

    private var overview: some View {
        GeometryReader { area in
            let width = area.size.width
            let fraction = 1 / zoom
            let start = min(1 - fraction, visible.start / max(1, measuredWidth * zoom))
            ZStack(alignment: .leading) {
                MiniTracks(index: index, revision: cache.revision, tint: palette.mint, secondary: palette.lavender)
                    .equatable()
                    .padding(.vertical, 8)
                Rectangle().fill(palette.mint.opacity(0.15))
                    .overlay { Rectangle().strokeBorder(palette.mint, lineWidth: 1) }
                    .frame(width: max(1, width * fraction), height: 34)
                    .offset(x: width * start)
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { point in
                guard let fit = TimelineViewport(durationTicks: duration, viewportWidth: width, zoom: 1) else { return }
                jump(fit.tick(atX: point.x))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Timeline overview")
            .accessibilityValue(overviewInterval(start, fraction))
            .accessibilityAdjustableAction { direction in moveCut(direction == .increment) }
        }
        .padding(.horizontal, 4)
        .frame(height: 44)
        .disabled(seekPending)
    }

    private func overviewInterval(_ start: Double, _ fraction: Double) -> String {
        guard let fit = TimelineViewport(durationTicks: duration, viewportWidth: 1, zoom: 1) else { return "" }
        return intervalLabel(fit.tick(atX: start)..<fit.tick(atX: start + fraction))
    }

    private func moveCut(_ forward: Bool) {
        jump(index.adjacent(to: playhead, forward: forward) ?? (forward ? duration : 0))
    }

    private func step(_ forward: Bool) {
        jump(TimelineNavigationPlan.step(from: playhead, forward: forward, duration: duration))
    }

    private func jump(_ tick: Int64) {
        guard !seekPending else { return }
        seek(tick)
        if let viewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: zoom) {
            let x = viewport.x(forTick: tick)
            if x < cache.offset + 10 || x > cache.offset + measuredWidth - 10 {
                let target = TimelineNavigationPlan.offset(viewport: viewport, tick: tick)
                motion { scrollPosition.scrollTo(x: target) }
            }
        }
    }

    private func anchor(width: Double) -> (Int64, Double) {
        guard let old = TimelineViewport(durationTicks: duration, viewportWidth: width, zoom: zoom) else { return (0, 0) }
        let tick = playhead
        let ratio = (old.x(forTick: tick) - cache.offset) / width
        if ratio > 0.05 && ratio < 0.95 { return (tick, ratio) }
        return (old.tick(atX: cache.offset + width * 0.5), 0.5)
    }

    private func setZoom(_ value: Double, pin: (Int64, Double)? = nil, animated: Bool = true) {
        guard value.isFinite else { return }
        let next = min(maximumZoom, max(1, value))
        let fixed = pin ?? anchor(width: measuredWidth)
        guard let viewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: next) else {
            zoom = next
            return
        }
        let target = TimelineNavigationPlan.offset(viewport: viewport, tick: fixed.0, anchor: fixed.1)
        let apply = {
            zoom = next
            scrollPosition.scrollTo(x: target)
        }
        if animated { motion(apply) } else { apply() }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .updating($pinching) { _, state, _ in state = true }
            .onChanged { value in
                guard !trimmingEdge else { return }
                if pinchOrigin == nil { pinchOrigin = (zoom, anchor(width: measuredWidth)) }
                guard let origin = pinchOrigin else { return }
                setZoom(origin.0 * value.magnification, pin: origin.1, animated: false)
            }
            .onEnded { _ in pinchOrigin = nil }
    }

    private func reveal(_ entry: TimelinePresentationIndex.Entry) {
        guard let viewport = TimelineViewport(durationTicks: duration, viewportWidth: measuredWidth, zoom: zoom) else { return }
        let start = viewport.x(forTick: entry.range.lowerBound)
        let right = viewport.x(forTick: entry.range.upperBound)
        guard right <= cache.offset || start >= cache.offset + measuredWidth else { return }
        let target = max(0, min(viewport.contentWidth - measuredWidth, start - 12))
        motion { scrollPosition.scrollTo(x: target) }
    }

    private func motion(_ changes: () -> Void) {
        if reduceMotion { changes() } else { withAnimation(.easeInOut(duration: 0.18)) { changes() } }
    }

    private func trackLabels(_ tracks: [TimelineLane]) -> some View {
        VStack(spacing: rowSpacing) {
            Image(systemName: "clock")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(height: rulerHeight)
                .accessibilityHidden(true)
            ForEach(tracks) { lane in
                let kinds = lane.kinds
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
        let byID = index.assets
        let range = TimelineNavigationPlan.covering(viewport, left: lower, right: upper)
        let thumbnailIDs = visibleThumbnails(viewport, range: range, window: window)
        let height = rulerHeight + CGFloat(tracks.count) * (laneHeight + rowSpacing)

        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: rowSpacing) {
                ruler(viewport, lower: lower, upper: upper)
                ForEach(tracks) { lane in
                    laneRow(lane, viewport: viewport, lower: lower, upper: upper, range: range,
                            thumbnailIDs: thumbnailIDs, byID: byID)
                        // The drag preview is drawn by the originating clip.
                        // Keep that lane above neighboring opaque rows while
                        // moving so its ghost remains visible at the drop.
                        .zIndex(movingTrack == lane.track ? 1 : 0)
                }
            }
            .frame(width: CGFloat(viewport.contentWidth), height: height, alignment: .topLeading)
            .overlay(alignment: .topLeading) {
                TimelinePlayhead(player: player, viewport: viewport, height: height, seekPending: seekPending)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .scrollPosition($scrollPosition)
        .scrollDisabled(trimmingEdge)
        .simultaneousGesture(pinch)
        .scrollIndicators(.visible)
        .onScrollGeometryChange(for: TimelineVisibleWindow.self) { geometry in
            let start = max(0, Double(geometry.visibleRect.minX))
            return TimelineVisibleWindow(start: start, width: max(0, Double(geometry.containerSize.width)) + 24)
        } action: { _, value in
            cache.offset = value.start
            let start = (value.start / 24).rounded(.down) * 24
            let next = TimelineVisibleWindow(start: start, width: value.width)
            if visible != next { visible = next }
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
            jump(viewport.tick(atX: Double(point.x)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("timeline.ruler")
        .accessibilityLabel("Timeline ruler")
        .accessibilityHint("Swipe up or down by one composition step, 1/30 second")
        .accessibilityAdjustableAction { direction in step(direction == .increment) }
    }

    private func visibleThumbnails(_ viewport: TimelineViewport, range: Range<Int64>,
                                   window: TimelineVisibleWindow) -> Set<UUID> {
        guard !compact else { return [] }
        let left = window.start + (visible.width > 0 ? 24 : 0)
        let right = min(viewport.contentWidth, window.start + viewport.viewportWidth)
        let snapshot = index
        func eligible(_ entry: TimelinePresentationIndex.Entry) -> Bool {
            let start = viewport.x(forTick: entry.range.lowerBound)
            guard start + 56 > left, start < right,
                  viewport.x(forTick: entry.range.upperBound) - start >= 132,
                  let asset = snapshot.assets[entry.clip.assetID] else { return false }
            return asset.kind != .audio
        }
        // Keep the existing four-thumbnail budget, selected first. No sort when panning.
        var ids = Set<UUID>()
        if let selectedEntry, eligible(selectedEntry) { ids.insert(selectedEntry.id) }
        for lane in snapshot.lanes {
            for entry in lane.entries(in: range) where eligible(entry) {
                ids.insert(entry.id)
                if ids.count == 4 { return ids }
            }
        }
        return ids
    }

    private func laneRow(_ lane: TimelineLane, viewport: TimelineViewport, lower: Double, upper: Double,
                         range: Range<Int64>, thumbnailIDs: Set<UUID>, byID: [UUID: MediaAsset]) -> some View {
        let gaps = lane.gaps(in: range)
        return ZStack(alignment: .topLeading) {
            palette.ground.opacity(0.94)
            ForEach(gaps) { gap in
                let left = max(lower, viewport.x(forTick: gap.range.lowerBound))
                let right = min(upper, viewport.x(forTick: gap.range.upperBound))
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
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard right-left >= 44 else { return }
                        contextGap = "\(lane.track):\(gap.id)"
                    }
                    .popover(isPresented:Binding(get:{contextGap == "\(lane.track):\(gap.id)"},set:{if !$0{contextGap=nil}})) {
                        VStack(alignment:.leading,spacing:4) {
                            Text(intervalLabel(gap.range)).font(.caption.monospacedDigit())
                            gapCommands(gap.range,track:lane.track,plan:selectedID.flatMap { DirectMovePlan(project:project,clipID:$0) })
                            Button("Done"){contextGap=nil}.frame(maxWidth:.infinity,minHeight:44)
                        }.padding(10).frame(width:240).presentationCompactAdaptation(.popover)
                    }
                    .offset(x: CGFloat(left), y: 4)
                    .allowsHitTesting(right-left>=44)
                    .accessibilityHidden(true)
                }
            }
            ForEach(lane.entries(in: range)) { entry in
                let clip = entry.clip
                let x = viewport.x(forTick: entry.range.lowerBound)
                let end = viewport.x(forTick: entry.range.upperBound)
                if end > lower && x < upper && end > x {
                    clipBlock(clip, asset: byID[clip.assetID], width: CGFloat(end - x), thumbnail: thumbnailIDs.contains(clip.id), viewport: viewport)
                        .frame(width: CGFloat(end - x), height: laneHeight)
                        .offset(x: CGFloat(x))
                }
            }
            if let entry = selectedEntry, entry.clip.track == lane.track {
                let left = viewport.x(forTick: entry.range.lowerBound)
                let right = viewport.x(forTick: entry.range.upperBound)
                if TimelineControlGeometry.inlineTrimHandles(width:right-left) {
                    if left >= lower - 44, left <= upper,
                       let plan = DirectTrimPlan(project: project, clipID: entry.id, edge: .leading) {
                        directHandle(plan, viewport: viewport, rail: false)
                            .frame(width: 44, height: laneHeight).offset(x: CGFloat(left))
                    }
                    if right >= lower, right <= upper + 44,
                       let plan = DirectTrimPlan(project: project, clipID: entry.id, edge: .trailing) {
                        directHandle(plan, viewport: viewport, rail: false)
                            .frame(width: 44, height: laneHeight).offset(x: CGFloat(right - 44))
                    }
                }
            }
        }
        .frame(width: CGFloat(viewport.contentWidth), height: laneHeight)
    }

    private func directHandle(_ plan: DirectTrimPlan, viewport: TimelineViewport, rail: Bool) -> some View {
        DirectTrimHandle(plan: plan,
                         pointsPerTick: viewport.contentWidth / Double(max(1, viewport.durationTicks)),
                         magnet: trimMagnet, disabled: editsLocked || seekPending, rail: rail,
                         active: { trimmingEdge = $0 }, commit: trimEdge)
            .id(plan.clip.id.uuidString + plan.edge.rawValue)
    }

    @ViewBuilder
    private func clipBlock(_ clip: Clip, asset: MediaAsset?, width: CGFloat, thumbnail: Bool, viewport: TimelineViewport) -> some View {
        let selected = clip.id == selectedID
        let accent = asset?.kind == .audio ? palette.lavender : palette.mint
        let count=index[clip.id]?.adjustments.count ?? 0
        let block = TimelineClipBlock(clip: clip, asset: asset, selected: selected, accent: accent,
                                      width: width, height: laneHeight, thumbnail: thumbnail,adjustmentCount:count)
        if width >= 44 {
            Button {
                if selected { contextClipID = clip.id }
                else { select(clip) }
            } label: { block }
                .buttonStyle(.plain)
                .disabled(seekPending)
                .accessibilityLabel("\(asset?.filename ?? "Clip"), track \(clip.track), start \(workspaceTime(clip.timelineStartTicks)), duration \(workspaceTime(clip.timelineDurationTicks, details: true))")
                .accessibilityIdentifier("timeline.clip." + clip.id.uuidString)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(Text("Applied edits · \(count)"))
                .accessibilityHint(selected ? "Tap for clip actions" : "Select clip and move playhead to its start")
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selected)
                .modifier(DirectMoveInteraction(project: project, clipID: clip.id,
                    pointsPerTick: viewport.contentWidth / Double(max(1, viewport.durationTicks)),
                    laneStride: laneHeight + rowSpacing, magnet: trimMagnet, disabled: editsLocked || seekPending,
                    active: { movingTrack = $0 ? clip.track : nil; trimmingEdge = $0 }, commit: moveClip))
                .popover(isPresented: Binding(get: { contextClipID == clip.id }, set: {
                    if !$0 && contextClipID == clip.id { contextClipID = nil }
                }), attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                    clipActionsPanel(clip)
                }
        } else {
            // Exact narrow interval is also tappable. Do not inflate into
            // neighboring clips; the list remains a 44pt accessibility fallback.
            block.contentShape(Rectangle()).onTapGesture {
                if !seekPending {if selected{contextClipID=clip.id}else{select(clip)}}
            }.modifier(DirectMoveInteraction(project: project, clipID: clip.id,
                pointsPerTick: viewport.contentWidth / Double(max(1, viewport.durationTicks)),
                laneStride: laneHeight + rowSpacing, magnet: trimMagnet, disabled: editsLocked || seekPending,
                active: { movingTrack = $0 ? clip.track : nil; trimmingEdge = $0 }, commit: moveClip))
                .popover(isPresented:Binding(get:{contextClipID==clip.id},set:{if !$0 && contextClipID==clip.id{contextClipID=nil}})) {
                    clipActionsPanel(clip)
                }
                .accessibilityHidden(true)
        }
    }

    /// Keep a deliberate escape visible even when all mutations are locked.
    /// Use the same panel for wide/narrow blocks and the selected-clip rail.
    private func clipActionsPanel(_ clip: Clip) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) { clipCommands(clip) }
                    .buttonStyle(.bordered)
            }.frame(maxHeight: 224)
            Divider()
            Button("Done") { contextClipID = nil; selectedActionsOpen = false }
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("timeline.actions.done")
        }.padding(8).frame(width: 220)
            .presentationCompactAdaptation(.popover)
    }

    private func actionLabel(_ title: LocalizedStringKey, icon: String) -> some View {
        Label(title, systemImage: icon)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
    }

    @ViewBuilder private func clipCommands(_ clip: Clip) -> some View {
        Button {
            contextClipID = nil; selectedActionsOpen = false; clipAction(clip, .duplicate)
        } label: { actionLabel("Duplicate", icon: "plus.square.on.square") }
            .disabled(editsLocked || seekPending)
        Button {
            contextClipID = nil; selectedActionsOpen = false; clipAction(clip, .split(playhead))
        } label: { actionLabel("Split at playhead", icon: "scissors") }
            .disabled(editsLocked || seekPending || playhead <= clip.timelineStartTicks ||
                      playhead >= clip.timelineStartTicks + clip.timelineDurationTicks)
        Button {
            contextClipID = nil; selectedActionsOpen = false; clipAction(clip, .trim)
        } label: {
            if index.assets[clip.assetID]?.kind == .image {
                actionLabel("Duration", icon: "timer")
            } else {
                actionLabel("Trim", icon: "arrow.left.and.right")
            }
        }.disabled(editsLocked || seekPending)
        Button(role: .destructive) {
            contextClipID = nil; selectedActionsOpen = false; clipAction(clip, .delete)
        } label: { actionLabel("Delete", icon: "trash") }
            .disabled(editsLocked || seekPending)
    }
}

enum TimelineClipAction {
    case duplicate, delete, split(Int64), trim
}

private struct TimelineVisibleWindow: Equatable {
    let start: Double
    let width: Double
}

private typealias TimelineLane = TimelinePresentationIndex.Lane

/// Swift arrays share storage for unchanged project snapshots. Nothing is
/// published during a view update and a different project cannot reuse old hits.
@MainActor
private final class TimelineIndexCache: ObservableObject {
    var offset = 0.0
    private var snapshot: Project?
    private var cached = TimelinePresentationIndex(Project())
    private(set) var revision: UInt64 = 0

    func value(for project: Project) -> TimelinePresentationIndex {
        if snapshot != project {
            cached = TimelinePresentationIndex(project)
            snapshot = project
            revision &+= 1
        }
        return cached
    }
}

private struct MiniTracks: View, Equatable {
    let index: TimelinePresentationIndex
    let revision: UInt64
    let tint: Color
    let secondary: Color

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.tint == rhs.tint && lhs.secondary == rhs.secondary
    }

    var body: some View {
        Canvas { context, size in
            guard let fit = TimelineViewport(durationTicks: index.duration, viewportWidth: size.width, zoom: 1) else { return }
            let height = size.height / CGFloat(max(1, index.lanes.count))
            for (row, lane) in index.lanes.enumerated() {
                let colour = lane.kinds == ["audio"] ? secondary : tint
                var path = Path()
                for entry in lane.entries {
                    let x = fit.x(forTick: entry.range.lowerBound)
                    let w = fit.x(forTick: entry.range.upperBound) - x
                    path.addRect(CGRect(x: x, y: CGFloat(row) * height, width: w, height: height * 0.8))
                }
                context.fill(path, with: .color(colour.opacity(0.52)))
            }
        }
    }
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
    let adjustmentCount:Int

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
                        HStack(spacing:3) {
                            if adjustmentCount>0 {
                                Text("FX \(adjustmentCount)").font(.caption2.monospacedDigit().weight(.semibold))
                                    .fixedSize().foregroundStyle(accent)
                            }
                            Text(workspaceTime(clip.timelineDurationTicks, details: true))
                                .font(.caption2.monospacedDigit()).lineLimit(1).foregroundStyle(accent)
                        }
                        if clip.reversed, width >= 90, height >= 58 {
                            Image(systemName: "arrow.left.arrow.right").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, width >= 62 ? 7 : 4)
                .padding(.vertical, 4)
                .clipped()
            } else if adjustmentCount>0,width>=20 {
                Text(adjustmentCount.formatted()).font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(accent).frame(maxWidth:.infinity)
                    .allowsHitTesting(false).accessibilityHidden(true)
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
