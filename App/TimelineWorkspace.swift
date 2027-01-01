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
    // A project-scoped host may supply the session and commit closure together.
    // Without that adapter the mounted view owns transient tools exclusively.
    var hostSession: Binding<TimelineEditSession>? = nil
    var applyBatch: ((TimelineBatchEditPlan) -> Void)? = nil

    @ObservedObject var keyboard = TimelineKeyPreferences.shared
    @State private var keyboardActive = false
    @State private var keyboardSuspended = false
    @State private var keySteps = TimelineJog()
    @State private var sheet: ToolSheet?
    @State private var sheetTick: Int64 = 0
    @State private var queuedCommand: TimelineCommand?
    @State private var sheetOriginal: MediaAsset?
    @State private var queuedOriginal: (id: UUID, revision: UInt64, page: ToolSheet)?
    @State private var pendingHit: (id: UUID, tick: Int64)?
    @State private var showJog = false
    @State private var showWaveforms = true
    @State private var commandMessage: String?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scene

    @State private var mountedSession = TimelineEditSession()
    @State private var snapMessage: String?
    private var binding: Binding<TimelineEditSession> { hostSession ?? $mountedSession }
    private var session: TimelineEditSession {
        get { binding.wrappedValue }
        nonmutating set { binding.wrappedValue = newValue }
    }


    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .caption) private var scaledLaneHeight: CGFloat = 66
    @SceneStorage("angel.creator.timeline.workbench.v1") private var storedLayout = ""
    @State private var workbench = TimelineWorkbench()
    @State private var toolsHidden = false
    @State private var workspaceWidth: CGFloat = 0

    private var arrangement: TimelineWorkbench.Layout {
        TimelineWorkbench.Layout(width: Double(workspaceWidth), settings: workbench,
                                 largeText: typeSize.isAccessibilitySize, focus: toolsHidden)
    }

    private var canDock: Bool {
        var candidate = workbench
        candidate.preferNavigator = true
        return TimelineWorkbench.Layout(width: Double(workspaceWidth), settings: candidate,
                                        largeText: typeSize.isAccessibilitySize, focus: false).docked
    }

    private var hiddenToolStatus: String {
        var labels = [proText("Keyboard focus"), proText(keyboardActive ? "Active" : "Off")]
        if session.isSelecting {
            labels.append(proText("Select multiple"))
            labels.append(proFormat("Selected clips %lld", Int64(session.selectedIDs.count)))
        }
        return labels.joined(separator: " · ")
    }

    private func toggleKeyboardFocus() {
        keyboardActive.toggle()
        feedback(keyboardActive ? "Keyboard active · Esc to leave" : "Keyboard off")
    }

    private var restoreTools: some View {
        Button { toolsHidden = false } label: {
            VStack(spacing: 2) {
                Image(systemName: "rectangle.expand.vertical")
                    .font(.system(size: 16, weight: .medium))
                HStack(spacing: 3) {
                    Image(systemName: keyboardActive ? "keyboard.fill" : "keyboard")
                        .foregroundStyle(keyboardActive ? palette.mint : Color.secondary)
                    if session.isSelecting {
                        Text(verbatim: session.selectedIDs.count > 99 ? "99+" : "\(session.selectedIDs.count)")
                            .monospacedDigit()
                            .foregroundStyle(palette.lavender)
                    }
                }
                .font(.system(size: 10, weight: .bold))
                .minimumScaleFactor(0.7)
                .lineLimit(1)
            }
            .foregroundStyle(palette.mint)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(proText("Restore tools"))
        .accessibilityValue(Text(verbatim: hiddenToolStatus))
        .accessibilityAction(named: Text(proText("Keyboard focus"))) { toggleKeyboardFocus() }
        .accessibilityIdentifier("timeline.restoreTools")
        .help(toolHelp(.focusWorkspace) + " · " + hiddenToolStatus)
        .contextMenu {
            Button(TimelineCommand.layout.title, systemImage: "slider.horizontal.3") { perform(.layout) }
            Button(proText("Keyboard focus"), systemImage: keyboardActive ? "keyboard.fill" : "keyboard") {
                toggleKeyboardFocus()
            }
            if session.isSelecting {
                Button(proText("Finish selecting clips"), systemImage: "xmark.circle") { session.clearSelection() }
            }
            Button(TimelineCommand.help.title, systemImage: "command") { perform(.help) }
        }
    }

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
    private var laneHeight: CGFloat { compact || (workbench.shortLanes && !typeSize.isAccessibilitySize) ? 44 : min(118, max(58, scaledLaneHeight)) }
    private var labelWidth: CGFloat { compact ? 44 : (typeSize.isAccessibilitySize ? 74 : 62) }
    var body: some View {
        let tracks = index.lanes
        VStack(alignment: .leading, spacing: compact ? 3 : 9) {
            if duration > 0, !tracks.isEmpty {
                if !toolsHidden { controls }
                if showJog && !toolsHidden {
                    TimelineJogStrip(playhead: { playhead }, duration: duration, seekPending: seekPending,
                                     seek: jump, zoom: { setZoom($0 ? zoom * 2 : zoom / 2) })
                        .id(cache.revision)
                        .disabled(keyboardSuspended)
                }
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
                        Text(proText("Timeline cannot fit this viewport.")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(height: rulerHeight + CGFloat(tracks.count) * (laneHeight + rowSpacing))
                .background(palette.ground, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(palette.hairline) }
                .overlay(alignment: .topTrailing) { feedbackBubble.padding(.trailing, 4).allowsHitTesting(false) }
                if !compact && !toolsHidden {
                    Text("Pinch to zoom. Tap a clip to select, hold and drag to move; tap it again for actions.")
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(proText("Add a clip to begin editing the timeline."))
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            }
        }
        // Reserve only horizontal space for the pinned browser. Neither the
        // tracks nor the host's preview gain an extra row when it is open.
        .padding(.trailing, arrangement.docked && duration > 0 ? arrangement.navigator + 8 : 0)
        .overlay(alignment: .trailing) {
            if duration > 0 && arrangement.docked {
                navigator.frame(width: arrangement.navigator)
            }
        }
        .onChange(of: selectedID) { _, id in
            contextClipID = nil; contextGap = nil; selectedActionsOpen = false; adjustmentsOpen = false
            if let id, let entry = index[id] { reveal(entry) }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { workspaceWidth = $0 }
        .onChange(of: storedLayout, initial: true) { _, payload in
            let restored = TimelineWorkbench(restoring: payload)
            if restored != workbench { workbench = restored }
        }
        .onChange(of: workbench) { _, settings in
            if settings.saved != storedLayout { storedLayout = settings.saved }
        }
        .sheet(isPresented: $showList, onDismiss: runAfterDismissal) { browser }
        .onChange(of: project, initial: true) { _, snapshot in
            session.reconcile(with: snapshot)
            keySteps.reset()
            pendingHit = nil
            queuedCommand = nil
            queuedOriginal = nil
            sheetOriginal = nil
            sheet = nil
            snapMessage = nil
        }
        .onChange(of: selectedEntry.map(SelectedPlacement.init)) { _, target in
            // A move, ripple or Undo can change the span without changing ID.
            if let target, let entry = index[target.id] { reveal(entry) }
            finishHit()
        }
        .onChange(of: seekPending) { _, _ in finishHit() }
        .onChange(of: inputReady) { _, ready in if !ready { keySteps.reset() } }
        .task(id: inputReady && keySteps.hasInput && !seekPending) {
            guard inputReady, !seekPending, keySteps.hasInput else { return }
            // Drain repeats against the actual player only after a seek settles.
            // A disabled, dismissed or replaced workspace discards its buffer.
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard !Task.isCancelled, inputReady,
                  let tick = keySteps.drain(from: playhead, duration: duration, pending: seekPending) else { return }
            jump(tick)
        }
        .onChange(of: scene) { _, value in if value != .active { keyboardActive = false } }
        .onDisappear {
            keyboardActive = false
            keySteps.reset()
            pendingHit = nil
            queuedCommand = nil
            queuedOriginal = nil
        }
        .background {
            if inputReady {
                TimelineKeyInput(layout: keyboard.layout, recording: false, onCommand: handleKey,
                                 lostFocus: { keyboardActive = false }).frame(width: 1, height: 1)
            }
        }
        .sheet(item: $sheet, onDismiss: runAfterDismissal, content: proSheet)
        .onChange(of: duration) { _, newLength in
            if newLength <= 0 { setZoom(1) }
        }
        .onChange(of: pinching) { _, active in if !active { pinchOrigin = nil } }
    }

    private struct SelectedPlacement: Equatable {
        let id: UUID
        let span: Range<Int64>

        init(_ entry: TimelinePresentationIndex.Entry) {
            id = entry.id
            span = entry.range
        }
    }

    private var selectedEntry: TimelinePresentationIndex.Entry? {
        selectedID.flatMap { index[$0] }
    }

    private var commandEntry: TimelinePresentationIndex.Entry? {
        session.commandTarget(hostID: selectedID).flatMap { index[$0] }
    }

    private var playhead: Int64 { workspaceTick(player.currentTime(), duration: duration) }

    private var controls: some View {
        let layout = arrangement
        return HStack(spacing: 2) {
            commandControls
                .buttonStyle(.plain)
                .background(palette.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 11))
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        Color.clear.frame(width: 1, height: 1).id("tools.start")
                        adjustmentButton
                        Button { selectedActionsOpen=true } label: {
                            Image(systemName:"ellipsis.circle").font(.callout.weight(.medium))
                                .frame(width:44,height:44).contentShape(Rectangle())
                        }.accessibilityLabel("Selected clip actions")
                            .accessibilityIdentifier("timeline.selected.actions")
                            .disabled(selectedEntry == nil || session.isSelecting)
                            .popover(isPresented:$selectedActionsOpen) {
                                if let entry=selectedEntry { clipActionsPanel(entry.clip) }
                            }
                        if !session.isSelecting, let entry=selectedEntry,
                           let viewport=TimelineViewport(durationTicks:duration,viewportWidth:measuredWidth,zoom:zoom),
                           !TimelineControlGeometry.inlineTrimHandles(width:viewport.x(forTick:entry.range.upperBound)-viewport.x(forTick:entry.range.lowerBound)),
                           let leading=DirectTrimPlan(project:project,clipID:entry.id,edge:.leading),
                           let trailing=DirectTrimPlan(project:project,clipID:entry.id,edge:.trailing) {
                            directHandle(leading,viewport:viewport,rail:true).frame(width:44,height:44)
                            directHandle(trailing,viewport:viewport,rail:true).frame(width:44,height:44)
                        }
                        tool(trimMagnet ? "magnet.fill" : "magnet", "Magnetic trim", "trimMagnet") { trimMagnet.toggle() }
                        ForEach(workbench.tools, id: \.self) { item in
                            stripControl(item)
                        }
                    }
                    .buttonStyle(.plain)
                }
                .scrollIndicators(.hidden)
                .onChange(of: workbench.tools) { _, _ in
                    reader.scrollTo("tools.start", anchor: .leading)
                }
            }
            if layout.overview > 0 {
                overview.frame(width: layout.overview)
                    .accessibilityIdentifier("timeline.overview")
            }
            TimelineWorkbenchButton(settings: workbench, layout: layout,
                                    selectionCount: session.selectedIDs.count, hasRange: session.range != nil,
                                    open: { perform(.layout) }, change: { workbench.mode = $0 }, perform: perform)
        }
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(palette.hairline).allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func stripControl(_ item: TimelineWorkbench.Item) -> some View {
        switch item {
        case .selection:
            TimelineSelectionPanel(project: project, session: binding, playhead: { playhead },
                                   seek: { jump($0) }, selectedID: selectedID, seekPending: seekPending,
                                   applyBatch: applyBatch, onPresentation: { keyboardSuspended = $0 })
                .disabled(seekPending)
                .foregroundStyle(session.isSelecting ? palette.mint : Color.primary)
            if session.isSelecting && !workbench.tools.contains(.command(.finishSelecting)) {
                Button { session.clearSelection() } label: {
                    Label("\(session.selectedIDs.count)", systemImage: "xmark.circle")
                        .font(.caption.monospacedDigit()).frame(minWidth: 46, minHeight: 44)
                }
                .accessibilityLabel(proText("Finish selecting clips"))
                .accessibilityValue(proFormat("Selected clips %lld", Int64(session.selectedIDs.count)))
            }
        case .waveform:
            tool("waveform", "Source waveforms", "waveforms") { showWaveforms.toggle() }
                .foregroundStyle(showWaveforms ? palette.lavender : Color.secondary)
                .accessibilityValue(proText(showWaveforms ? "On" : "Off"))
                .help(proText("Source peak and RMS before gain. Dots mark unmeasured audio."))
        case .command(.fit):
            Button { perform(.fit) } label: {
                HStack(spacing: 4) {
                    Text(proText("Fit")).font(.caption.weight(.semibold))
                    Text(scaleLabel).font(.caption2.monospacedDigit()).foregroundStyle(palette.mint)
                }.padding(.horizontal, 6).frame(minWidth: 46, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(proText("Fit timeline")).accessibilityValue(Text(scaleLabel))
            .accessibilityIdentifier("timeline.fit")
            .help(toolHelp(.fit))
            .hoverEffect(.highlight)
        case .command(let action):
            if action == .previousCut || action == .find {
                Divider().frame(height: 22)
            }
            commandButton(action)
        }
    }

    private func toolHelp(_ command: TimelineCommand) -> String {
        guard let key = keyboard.layout[command]?.label else { return command.toolLabel }
        return command.toolLabel + " · " + key
    }

    private func isLit(_ command: TimelineCommand) -> Bool {
        switch command {
        case .toggleSnap: session.snapEnabled
        case .toggleMulti: session.isSelecting
        case .markIn: session.inTick != nil
        case .markOut: session.outTick != nil
        case .markClip: session.range != nil
        case .clipList: arrangement.docked
        case .jog: showJog
        default: false
        }
    }

    private func commandButton(_ action: TimelineCommand) -> some View {
        let lit = isLit(action)
        return Button { perform(action) } label: {
            Group {
                if action == .markIn || action == .markOut {
                    Text(verbatim: action == .markIn ? "IN" : "OUT").font(.caption.bold().monospaced())
                } else if action == .stepForward || action == .stepBack {
                    VStack(spacing: 1) {
                        Image(systemName: action.workbenchIcon)
                        Text(verbatim: "1/30").font(.system(size: 10, weight: .medium, design: .monospaced))
                    }
                } else {
                    Image(systemName: action.workbenchIcon)
                }
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(lit ? palette.mint : Color.primary)
            .frame(width: 46, height: 44)
            .contentShape(Rectangle())
            .background(lit ? palette.mint.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 10))
        }
        .hoverEffect(.highlight)
        .disabled(!canPerform(action) || (seekPending && [.stepBack, .stepForward].contains(action)))
        .accessibilityLabel(action.toolLabel)
        .accessibilityAddTraits(lit ? .isSelected : [])
        .accessibilityIdentifier("timeline." + action.toolIdentifier)
        .help(toolHelp(action))
    }

    @ViewBuilder
    private var feedbackBubble: some View {
        if let commandMessage {
            Text(commandMessage).font(.caption.weight(.medium)).padding(8)
                .background(palette.ground, in: Capsule())
                .allowsHitTesting(false)
                .accessibilityIdentifier("timeline.command.result")
                .task(id: commandMessage) {
                    do { try await Task.sleep(for: .seconds(1.45)) } catch { return }
                    self.commandMessage = nil
                }
        } else if let snapMessage, session.snapEnabled {
            Label(snapMessage, systemImage: "scope")
                .font(.caption.weight(.medium)).padding(8)
                .background(palette.ground, in: Capsule())
                .accessibilityIdentifier("timeline.snap.result")
                .allowsHitTesting(false)
                .task(id: snapMessage) {
                    do { try await Task.sleep(for: .seconds(1.35)) } catch { return }
                    self.snapMessage = nil
                }
        }
    }

    private var scaleLabel: String {
        zoom.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private func tool(_ symbol: String, _ label: String, _ key: String, disabled: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.callout.weight(.medium))
                .frame(minWidth: 46, minHeight: 44).contentShape(Rectangle())
        }
        .disabled(disabled)
        .hoverEffect(.highlight)
        .help(Text(proText(label)))
        .accessibilityLabel(proText(label))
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
                                    Label(LocalizedStringKey(item.element.timelineTitleKey),systemImage:"checkmark.circle.fill")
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


    private var browser: some View {
        NavigationStack {
            List {
                listPicker
                navigatorContents
            }
            .navigationTitle(proText("Clips and gaps"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if canDock {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            workbench.preferNavigator = true
                            toolsHidden = false
                            showList = false
                        } label: { Label(proText("Pin clips and gaps"), systemImage: "sidebar.right") }
                        .accessibilityIdentifier("timeline.pinNavigator")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(proText("Done")) { showList = false }
                }
            }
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

    private var listPicker: some View {
        Picker(proText("Navigate"), selection: $showGaps) {
            Text(proText("Clips")).tag(false)
            Text(proText("Gaps")).tag(true)
        }
        .pickerStyle(.segmented)
    }

    private var navigator: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                listPicker.padding(.leading, 7)
                Button { workbench.preferNavigator = false } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(palette.mint)
                        .frame(width: 46, height: 46)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(proText("Unpin navigator"))
                .accessibilityIdentifier("timeline.navigator.close")
                .help(proText("Unpin navigator"))
                .hoverEffect(.highlight)
            }
            Divider()
            ScrollViewReader { reader in
                List { navigatorContents }
                    .listStyle(.plain).scrollContentBackground(.hidden)
                    .onChange(of: commandEntry?.id, initial: true) { _, selected in
                        if !showGaps, let selected { reader.scrollTo(selected, anchor: .center) }
                    }
                    .onChange(of: showGaps) { _, showing in
                        if !showing, let selected = commandEntry?.id { reader.scrollTo(selected, anchor: .center) }
                    }
            }
        }
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(palette.hairline).allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var navigatorContents: some View {
        let movePlan=selectedID.flatMap { DirectMovePlan(project:project,clipID:$0) }
        if showGaps && index.lanes.allSatisfy({ $0.gaps.isEmpty }) {
            Text(proText("No empty intervals on these tracks."))
        }
        ForEach(index.lanes) { lane in
            if !showGaps || !lane.gaps.isEmpty {
                Section(proFormat("Track %lld", Int64(lane.track))) {
                    if showGaps {
                        ForEach(lane.gaps) { gap in
                            VStack(alignment:.leading,spacing:4) {
                                Label(intervalLabel(gap.range), systemImage: "rectangle.dashed")
                                    .font(.subheadline.monospacedDigit())
                                gapCommands(gap.range,track:lane.track,plan:movePlan)
                            }.buttonStyle(.borderless)
                                .accessibilityIdentifier("timeline.gap.\(lane.track).\(gap.id)")
                        }
                    } else {
                        ForEach(lane.entries) { entry in pickButton(entry) }
                    }
                }
                .disabled(seekPending)
            }
        }
    }

    private func pickButton(_ entry: TimelinePresentationIndex.Entry) -> some View {
        let asset = index.assets[entry.clip.assetID]
        let revision = cache.revision
        return Button {
            showList = false
            select(entry.clip)
            reveal(entry)
        } label: {
            HStack {
                Image(systemName: isSelected(entry.id) ? "checkmark.circle.fill" : mediaSymbol(asset))
                VStack(alignment: .leading) {
                    Text(asset?.filename ?? proText("Clip")).lineLimit(2)
                    Text(intervalLabel(entry.range)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer(minLength:4)
                Text("Edits \(entry.adjustments.count)").font(.caption2.monospacedDigit())
                    .foregroundStyle(entry.adjustments.isEmpty ? Color.secondary : palette.mint)
            }.frame(minHeight: 44)
        }
        .contextMenu { clipMenu(entry.clip, revision: revision) }
        .accessibilityActions { clipMenu(entry.clip, revision: revision) }
        .accessibilityHint(proText(session.isSelecting ? "Toggle this clip in the selection" : "Select clip and move playhead to its start"))
        .accessibilityAddTraits(isSelected(entry.id) ? .isSelected : [])
        .accessibilityIdentifier("timeline.pick.\(entry.range.lowerBound)")
    }

    private func intervalLabel(_ range: Range<Int64>) -> String {
        workspaceTime(range.lowerBound, details: true) + " – " + workspaceTime(range.upperBound, details: true)
    }

    private func isSelected(_ id: UUID) -> Bool {
        session.isSelecting ? session.selectedIDs.contains(id) : id == selectedID
    }

    private func select(_ clip: Clip) {
        guard !seekPending else { return }
        if session.isSelecting {
            session.toggle(clip.id)
        } else {
            choose(clip)
        }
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
            .accessibilityLabel(proText("Timeline overview"))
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
        snapMessage = nil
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
            Group { if toolsHidden { restoreTools } else { keyboardButton } }
                .frame(height: rulerHeight)
            ForEach(tracks) { lane in
                let kinds = lane.kinds
                VStack(spacing: 4) {
                    Image(systemName: kinds == ["audio"] ? "waveform" : kinds == ["image"] ? "photo" : "rectangle.stack")
                        .foregroundStyle(kinds == ["audio"] ? palette.lavender : palette.mint)
                    Text("T\(lane.track)").font(.caption2.monospacedDigit().weight(.medium))
                        .lineLimit(1).minimumScaleFactor(0.5)
                    if !compact && laneHeight > 44 {
                        Text(proText(kinds == ["audio"] ? "Audio" : kinds == ["image"] ? "Still" : kinds == ["video"] ? "Video" : "Mixed"))
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }
                }
                .frame(maxWidth: .infinity).frame(height: laneHeight)
                .accessibilityElement(children: .ignore).accessibilityLabel(proFormat("Track %lld", Int64(lane.track)))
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
                TimelineSelectionGuides(viewport: viewport, lower: lower, upper: upper, session: session)
                    .frame(width: CGFloat(upper - lower), height: height)
                    .offset(x: CGFloat(lower))
                    .allowsHitTesting(false).accessibilityHidden(true)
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
            let next = session.snap(atX: Double(point.x), in: viewport, cuts: index.cuts,
                                    playhead: playhead, radius: 9)
            jump(next)
            if let snap = session.lastSnap {
                switch snap.kind {
                case .cut: snapMessage = proText("Cut")
                case .marker: snapMessage = proText("Marker")
                case .playhead: snapMessage = proText("Playhead")
                }
                snapMessage = (snapMessage ?? "") + " · " + workspaceTime(next, details: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("timeline.ruler")
        .modifier(TimelinePositionValue(playhead: { playhead }, pending: seekPending))
        .accessibilityLabel(proText("Timeline ruler"))
        .accessibilityHint(proText("Swipe up or down by one composition step, 1/30 second"))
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
        if let commandEntry, eligible(commandEntry) { ids.insert(commandEntry.id) }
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
        let layout = TimelineLaneWindow(lane, viewport: viewport, lower: lower, upper: upper)
        return ZStack(alignment: .topLeading) {
            palette.ground.opacity(0.94)
            if !layout.narrow.isEmpty {
                let chosen = session.isSelecting ? session.selectedIDs : Set([selectedID].compactMap { $0 })
                NarrowTimelineClips(spans: layout.narrow, selected: chosen, lower: lower, media: byID)
                    .frame(width: CGFloat(upper - lower), height: laneHeight)
                    .contentShape(Rectangle())
                    .onTapGesture(coordinateSpace: .local) { point in
                        guard !seekPending,
                              let item = lane.entry(atX: lower + Double(point.x), in: viewport) else { return }
                        select(item.clip)
                    }
                    .offset(x: CGFloat(lower))
                    .accessibilityHidden(true)
            }
            ForEach(layout.gaps) { gap in
                let left = max(lower, viewport.x(forTick: gap.range.lowerBound))
                let right = min(upper, viewport.x(forTick: gap.range.upperBound))
                if right > left {
                    ZStack {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(palette.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                        if right - left >= 48 {
                            Text(proText("GAP")).font(.caption2.monospaced()).tracking(1).foregroundStyle(Color.secondary.opacity(0.7))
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
            ForEach(layout.blocks) { entry in
                let clip = entry.clip
                let x = viewport.x(forTick: entry.range.lowerBound)
                let end = viewport.x(forTick: entry.range.upperBound)
                if end > lower && x < upper && end > x {
                    clipBlock(clip, asset: byID[clip.assetID], width: CGFloat(end - x),
                              thumbnail: thumbnailIDs.contains(clip.id), viewport: viewport, visibleTicks: range)
                        .frame(width: CGFloat(end - x), height: laneHeight)
                        .offset(x: CGFloat(x))
                }
            }
            if !session.isSelecting, let entry = selectedEntry, entry.clip.track == lane.track {
                let left = viewport.x(forTick: entry.range.lowerBound)
                let right = viewport.x(forTick: entry.range.upperBound)
                if right-left < 8, right > lower, left < upper, right > left {
                    clipBlock(entry.clip,asset:byID[entry.clip.assetID],width:CGFloat(right-left),
                        thumbnail:false,viewport:viewport,visibleTicks:range)
                        .frame(width:CGFloat(right-left),height:laneHeight).offset(x:CGFloat(left))
                }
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
                         magnet: trimMagnet, disabled: editsLocked || seekPending || session.isSelecting, rail: rail,
                         active: { trimmingEdge = $0 }, commit: trimEdge)
            .id(plan.clip.id.uuidString + plan.edge.rawValue)
    }

    @ViewBuilder
    private func clipBlock(_ clip: Clip, asset: MediaAsset?, width: CGFloat, thumbnail: Bool,
                           viewport: TimelineViewport, visibleTicks: Range<Int64>) -> some View {
        let selected = isSelected(clip.id)
        let accent = asset?.kind == .audio ? palette.lavender : palette.mint
        let count=index[clip.id]?.adjustments.count ?? 0
        let block = TimelineClipBlock(clip: clip, asset: asset, selected: selected, accent: accent,
                                      width: width, height: laneHeight, thumbnail: thumbnail,
                                      adjustmentCount: count, visibleTicks: showWaveforms ? visibleTicks : nil)
        if width >= 44 {
            let revision = cache.revision
            Button {
                if !session.isSelecting && clip.id == selectedID { contextClipID = clip.id }
                else { select(clip) }
            } label: { block }
                .buttonStyle(.plain)
                .disabled(seekPending)
                .accessibilityLabel(proFormat("%@, track %lld, start %@, duration %@", asset?.filename ?? proText("Clip"), Int64(clip.track), workspaceTime(clip.timelineStartTicks), workspaceTime(clip.timelineDurationTicks, details: true)))
                .accessibilityActions { clipMenu(clip, revision: revision) }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("timeline.clip." + clip.id.uuidString)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityValue(Text("Applied edits · \(count)"))
                .accessibilityHint(session.isSelecting ? "Toggle this clip in the selection" : selected ? "Tap for clip actions" : "Select clip and move playhead to its start")
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selected)
                .modifier(DirectMoveInteraction(project: project, clipID: clip.id,
                    pointsPerTick: viewport.contentWidth / Double(max(1, viewport.durationTicks)),
                    laneStride: laneHeight + rowSpacing, magnet: trimMagnet, disabled: editsLocked || seekPending || session.isSelecting,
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
                if !seekPending {if !session.isSelecting && selected{contextClipID=clip.id}else{select(clip)}}
            }.modifier(DirectMoveInteraction(project: project, clipID: clip.id,
                pointsPerTick: viewport.contentWidth / Double(max(1, viewport.durationTicks)),
                laneStride: laneHeight + rowSpacing, magnet: trimMagnet, disabled: editsLocked || seekPending || session.isSelecting,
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
                VStack(alignment: .leading, spacing: 4) {
                    clipCommands(clip)
                    Divider()
                    clipMenu(clip,revision:cache.revision)
                }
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
            .accessibilityIdentifier("timeline.actions.duplicate")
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
        }.accessibilityIdentifier("timeline.actions.trim").disabled(editsLocked || seekPending)
        Button(role: .destructive) {
            contextClipID = nil; selectedActionsOpen = false; clipAction(clip, .delete)
        } label: { actionLabel("Delete", icon: "trash") }
            .disabled(editsLocked || seekPending)
    }
}

enum TimelineClipAction {
    case duplicate, delete, split(Int64), trim
}

/// One lightweight drawing surface per lane, independent of the number of
/// edits in a dense fit view. The 44-point searchable list remains available.
private struct NarrowTimelineClips: View {
    @Environment(\.editorPalette) private var palette
    let spans: [TimelineLaneWindow.Span]
    let selected: Set<UUID>
    let lower: Double
    let media: [UUID: MediaAsset]

    var body: some View {
        Canvas { context, size in
            var picture = Path()
            var audio = Path()
            var selection = Path()
            for item in spans {
                let rect = CGRect(x: item.left - lower, y: 1, width: item.right - item.left,
                                  height: max(1, size.height - 2))
                if selected.contains(item.id) { selection.addRect(rect) }
                else if media[item.assetID]?.kind == .audio { audio.addRect(rect) }
                else { picture.addRect(rect) }
            }
            context.fill(picture, with: .color(palette.mint.opacity(0.42)))
            context.fill(audio, with: .color(palette.lavender.opacity(0.52)))
            context.fill(selection, with: .color(palette.mint))
            context.stroke(selection, with: .color(.primary), lineWidth: 1)
        }
    }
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

/// Match CutDesk.playheadTick and Split, including fractional media ticks.
func workspaceTick(_ time: CMTime, duration: Int64) -> Int64 {
    guard time.isNumeric, duration > 0 else { return 0 }
    let scaled = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundHalfAwayFromZero)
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
    let visibleTicks: Range<Int64>?

    private var waveHeight: CGFloat {
        guard visibleTicks != nil, let asset, asset.kind != .image, !clip.reversed, width >= 8 else { return 0 }
        return height < 58 ? 13 : min(24, height * 0.30)
    }

    var body: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: min(6, width / 2))
                .fill(accent.opacity(selected ? 0.26 : 0.12))
            if width >= 44 {
                HStack(alignment: .center, spacing: 6) {
                    if thumbnail, let asset, asset.kind != .audio {
                        TimelineThumbnailView(asset: asset, sourceTick: firstSourceTick)
                            .frame(width: 49, height: max(26, height - waveHeight - 14))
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
                        Text(asset?.filename ?? proText("Clip")).font(.caption2.weight(.semibold)).lineLimit(1)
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
                .frame(height: max(1, height - waveHeight))
                .clipped()
                .frame(height: height, alignment: .top)
            } else if adjustmentCount > 0, width >= 20 {
                Text(adjustmentCount.formatted()).font(.caption2.monospacedDigit().bold())
                    .foregroundStyle(accent).frame(maxWidth:.infinity)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            if waveHeight > 0, let asset, let visibleTicks {
                TimelineWaveform(asset: asset, clip: clip, visibleTicks: visibleTicks, tint: accent)
                    .frame(width: width, height: max(1, waveHeight - 3))
                    .padding(.bottom, 3)
                    .frame(width: width, height: height, alignment: .bottom)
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
                Text(seekPending ? proText("Seeking") : workspaceTime(tick, details: true))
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


// MARK: - Desktop controls

private extension TimelineWorkspace {
    enum ToolSheet: String, Identifiable {
        case commands, find, timecode, review, extractAudio, soundLibrary, mediaDetails, layout
        var id: String { rawValue }
    }

    var keyboardButton: some View {
        Button(action: toggleKeyboardFocus) {
            Image(systemName: keyboardActive ? "keyboard.fill" : "keyboard")
                .font(.callout.weight(.medium))
                .foregroundStyle(keyboardActive ? palette.mint : Color.secondary)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(proText("Keyboard focus"))
        .accessibilityValue(proText(keyboardActive ? "Active" : "Off"))
        .accessibilityIdentifier("timeline.keyboard")
        .help(proText("Focus the timeline. Press Esc to release it."))
        .contextMenu {
            Button(proText("Commands and shortcuts"), systemImage: "command") { perform(.help) }
            Button(proText("Go to timecode"), systemImage: "timer") { perform(.timecode) }
        }
    }

    @ViewBuilder
    var commandControls: some View {
        tool("command.square", "Commands and shortcuts", "commands") { perform(.help) }
            .foregroundStyle(palette.mint)
            .help(toolHelp(.help))
            .contextMenu {
                Button(proText("Timeline layout"), systemImage: "slider.horizontal.3") { perform(.layout) }
                Button(proText(showWaveforms ? "Hide waveforms" : "Show waveforms"), systemImage: "waveform") {
                    showWaveforms.toggle()
                }
                Button(proText("Go to timecode"), systemImage: "timer") { perform(.timecode) }
                Button(proText("Find in timeline"), systemImage: "magnifyingglass") { perform(.find) }
                Button(proText("Review timeline"), systemImage: "checklist") { perform(.review) }
                Button(proText("Sound library"), systemImage: "music.note.list") { perform(.soundLibrary) }
                Button(proText("Show or hide jog wheel"), systemImage: "dial.medium") { perform(.jog) }
            }
    }

    enum ClipAction {
        case extract, details, fit, start, end, mark, toggle, selectTrack
    }

    /// The row, clip and VoiceOver actions share the same target. Reject an
    /// already open menu after a different revision replaces its project.
    @ViewBuilder
    func clipMenu(_ clip: Clip, revision: UInt64) -> some View {
        if revision == cache.revision, index[clip.id]?.clip == clip {
            if index.assets[clip.assetID]?.kind == .video {
                Button(proText("Extract original audio"), systemImage: "waveform.badge.plus") {
                    act(.extract, on: clip, revision: revision)
                }
            }
            Button(tagText("Media details and tags"), systemImage: "info.circle") {
                act(.details, on: clip, revision: revision)
            }
            .disabled(index.assets[clip.assetID] == nil)
            Button(proText("Fit selected clip"), systemImage: "scope") { act(.fit, on: clip, revision: revision) }
            Button(proText("Start of selection"), systemImage: "arrow.left.to.line") {
                act(.start, on: clip, revision: revision)
            }
            Button(proText("End of selection"), systemImage: "arrow.right.to.line") {
                act(.end, on: clip, revision: revision)
            }
            Divider()
            Button(proText("Mark selected clip"), systemImage: "selection.pin.in.out") {
                act(.mark, on: clip, revision: revision)
            }
            Button(proText("Toggle in selection"), systemImage: "checkmark.rectangle.stack") {
                act(.toggle, on: clip, revision: revision)
            }
            Button(proText("Select current track"), systemImage: "rectangle.stack") {
                act(.selectTrack, on: clip, revision: revision)
            }
        }
    }

    func act(_ action: ClipAction, on clip: Clip, revision: UInt64) {
        guard scene == .active, isEnabled, !seekPending, sheet == nil, revision == cache.revision,
              let entry = index[clip.id], entry.clip == clip else { return }
        contextClipID=nil; selectedActionsOpen=false
        switch action {
        case .extract: openOriginal(for: clip, page: .extractAudio)
        case .details: openOriginal(for: clip, page: .mediaDetails)
        case .fit:
            showList = false
            fitClip(entry)
        case .start, .end:
            showList = false
            jump(action == .start ? entry.range.lowerBound : entry.range.upperBound)
        case .mark:
            do {
                try session.markClip(clip)
                showList = false
                commandMessage = TimelineCommand.markClip.title + " · " + TimelineTimecode.format(entry.range.lowerBound)
            } catch { feedback("Unavailable at this position") }
        case .toggle: session.toggle(clip.id)
        case .selectTrack: session.selectTrack(clip.track, in: project)
        }
    }

    func openOriginal(for clip: Clip, page: ToolSheet) {
        guard isEnabled, scene == .active, !seekPending, sheet == nil,
              index[clip.id]?.clip == clip, let original = index.assets[clip.assetID],
              page == .mediaDetails || (page == .extractAudio && original.kind == .video) else { return }
        player.pause()
        keySteps.reset()
        keyboardSuspended = true
        if showList {
            // SwiftUI can present one sheet here at a time. Never reuse the
            // highlighted host clip after dismissing a different row's menu.
            queuedOriginal = (clip.id, cache.revision, page)
            showList = false
            return
        }
        sheetOriginal = original
        sheet = page
    }

    func fitClip(_ entry: TimelinePresentationIndex.Entry) {
        setZoom(TimelineNavigationPlan.focus(entry.range, duration: duration), pin: (entry.range.lowerBound, 0))
    }

    @ViewBuilder
    func proSheet(_ page: ToolSheet) -> some View {
        switch page {
        case .layout:
            TimelineWorkbenchSheet(settings: workbench, keyboard: keyboard.layout, canDock: canDock, compact: compact) {
                settings, hide in
                guard sheet == .layout else { return }
                workbench = settings
                toolsHidden = hide
                sheet = nil
            }
        case .commands:
            TimelineCommandSheet(preferences: keyboard, available: canPerform) { action in
                queuedCommand = action
                sheet = nil
            }
        case .timecode:
            TimelineTimecodeSheet(current: sheetTick, duration: duration, seek: jump)
        case .soundLibrary: SoundShelfView()
        case .mediaDetails:
            if let original = sheetOriginal { MediaDetailsSheet(asset: original).id(original.id) }
        case .extractAudio:
            if let original = sheetOriginal { AudioFileSheet(asset: original).id(original.id) }
        case .review:
            let captured = index
            let revision = cache.revision
            TimelineReviewSheet(index: captured, work: session.range) { location, mark in
                guard revision == cache.revision, sheet == .review,
                      !seekPending, isEnabled, scene == .active else { return }
                reviewPosition(location, mark: mark, in: captured)
            }
        case .find:
            TimelineFindSheet(index: index, selectedID: commandEntry?.id, current: sheetTick) { clip, tick in
                guard !seekPending, let hit = index[clip.id], hit.clip == clip,
                      hit.range.contains(tick) else { return }
                if selectedID == clip.id {
                    jump(tick)
                } else {
                    if tick != hit.range.lowerBound { pendingHit = (hit.id, tick) }
                    choose(hit.clip)
                    reveal(hit)
                }
            }
        }
    }

    private func reviewPosition(_ location: TimelineReview.Location, mark: Bool,
                                in captured: TimelinePresentationIndex) {
        let span = location.span
        guard !span.isEmpty, span.lowerBound >= 0, span.upperBound <= duration else { return }
        let entry = location.clipID.flatMap { captured[$0] }
        if let id = location.clipID {
            guard let entry, index[id]?.clip == entry.clip,
                  entry.range.lowerBound <= span.lowerBound, entry.range.upperBound >= span.upperBound else { return }
        }
        if mark {
            do {
                var next = session
                try location.mark(in: &next)
                session = next
            } catch { feedback("Unavailable at this position"); return }
        }
        if let entry, selectedID != entry.id {
            if span.lowerBound != entry.range.lowerBound { pendingHit = (entry.id, span.lowerBound) }
            choose(entry.clip)
        } else {
            jump(span.lowerBound)
        }
        let focus = TimelineNavigationPlan.focus(span, duration: duration)
        setZoom(max(1, focus * 0.8), pin: (span.lowerBound, 0.1))
    }

    func finishHit() {
        guard let hit = pendingHit, !seekPending else { return }
        pendingHit = nil
        guard selectedID == hit.id, let item = index[hit.id], item.range.contains(hit.tick) else { return }
        jump(hit.tick)
    }

    var inputReady: Bool {
        keyboardActive && !keyboardSuspended && sheet == nil && !showList &&
            isEnabled && scene == .active && duration > 0
    }

    func handleKey(_ action: TimelineCommand) {
        guard inputReady else { return }
        switch action {
        case .stepBack, .stepForward:
            keySteps.enqueue(action == .stepForward ? 1 : -1)
        default:
            if canPerform(action) { keySteps.reset() }
            perform(action)
        }
    }

    func runAfterDismissal() {
        keyboardSuspended = false
        sheetOriginal = nil
        if let target = queuedOriginal {
            queuedOriginal = nil
            queuedCommand = nil
            guard target.revision == cache.revision, !showList, let entry = index[target.id] else { return }
            openOriginal(for: entry.clip, page: target.page)
            return
        }
        guard let action = queuedCommand else { return }
        queuedCommand = nil
        if isEnabled && scene == .active { perform(action) }
    }

    func canPerform(_ action: TimelineCommand) -> Bool {
        guard !seekPending || [.help, .layout, .cycleTools, .focusWorkspace, .zoomOut, .zoomIn, .fit, .focusClip, .pause, .jog].contains(action) else { return false }
        switch action {
        case .mediaDetails:
            guard let clip = commandEntry?.clip else { return false }
            return index.assets[clip.assetID] != nil
        case .extractAudio:
            guard let clip = commandEntry?.clip else { return false }
            return index.assets[clip.assetID]?.kind == .video
        case .playPause, .pause: return player.currentItem != nil && player.currentItem?.status != .failed
        case .clipStart, .clipEnd, .focusClip, .markClip, .selectTrack: return commandEntry != nil
        case .zoomOut: return zoom > 1
        case .zoomIn: return zoom < maximumZoom
        case .goIn: return session.inTick != nil
        case .goOut: return session.outTick != nil
        case .clearRange: return session.inTick != nil || session.outTick != nil
        case .previousMarker, .nextMarker: return !session.markers.isEmpty
        case .selectRange: return session.range != nil
        case .finishSelecting: return session.isSelecting
        default: return true
        }
    }

    func feedback(_ key: String) {
        commandMessage = proText(key)
    }

    func perform(_ action: TimelineCommand) {
        guard canPerform(action) else {
            if session.isSelecting && commandEntry == nil &&
                [.mediaDetails, .extractAudio, .clipStart, .clipEnd, .focusClip, .markClip, .selectTrack].contains(action) {
                feedback("Select one clip to use this command.")
            } else {
                feedback("Unavailable at this position")
            }
            return
        }
        let tick = playhead
        switch action {
        case .playPause:
            if player.timeControlStatus != .paused { player.pause() }
            else if tick >= duration { jump(0) }
            else { player.play() }
        case .pause: player.pause()
        case .stepBack, .stepForward: step(action == .stepForward)
        case .secondBack, .secondForward:
            let delta = Int64(Project.timescale) * (action == .secondForward ? 1 : -1)
            jump(TransportTicks.offset(tick, by: delta, duration: duration))
        case .previousCut, .nextCut: moveCut(action == .nextCut)
        case .projectStart: jump(0)
        case .projectEnd: jump(duration)
        case .clipStart, .clipEnd:
            if let range = commandEntry?.range { jump(action == .clipStart ? range.lowerBound : range.upperBound) }
        case .zoomOut: setZoom(zoom / 2)
        case .zoomIn: setZoom(zoom * 2)
        case .fit: setZoom(1)
        case .focusClip:
            if let commandEntry { fitClip(commandEntry) }
        case .jog:
            if toolsHidden { toolsHidden = false; showJog = true }
            else { showJog.toggle() }
        case .layout:
            keyboardSuspended = true
            sheet = .layout
        case .cycleTools:
            toolsHidden = false
            workbench.cycle()
            commandMessage = workbench.mode.title
        case .focusWorkspace:
            toolsHidden.toggle()
            commandMessage = nil
            snapMessage = nil
        case .toggleNavigator:
            if canDock {
                workbench.preferNavigator = !arrangement.docked
                toolsHidden = false
            } else {
                keyboardSuspended = true
                showList = true
            }
        case .markIn, .markOut, .markClip, .addMarker:
            do {
                switch action {
                case .markIn: try session.markIn(at: tick)
                case .markOut: try session.markOut(at: tick)
                case .markClip:
                    if let clip = commandEntry?.clip { try session.markClip(clip) }
                case .addMarker: try session.addMarker(at: tick, color: .gold, note: "")
                default: return
                }
                commandMessage = action.title + " · " + TimelineTimecode.format(action == .markClip ? session.inTick ?? tick : tick)
            } catch { feedback("IN must come before OUT") }
        case .clearRange: session.clearRange()
        case .goIn: if let value = session.inTick { jump(value) }
        case .goOut: if let value = session.outTick { jump(value) }
        case .previousMarker, .nextMarker:
            let markers = session.markers
            let target = action == .nextMarker
                ? (markers.first(where: { $0.tick > tick }) ?? markers.first)
                : (markers.last(where: { $0.tick < tick }) ?? markers.last)
            if let target { jump(target.tick) }
        case .toggleSnap:
            session.snapEnabled.toggle()
            feedback(session.snapEnabled ? "Snap on" : "Snap off")
        case .selectRange: session.selectRange(in: project)
        case .selectTrack:
            if let track = commandEntry?.clip.track { session.selectTrack(track, in: project) }
        case .finishSelecting: session.clearSelection()
        case .toggleMulti:
            if session.isSelecting { session.clearSelection() } else { session.isSelecting = true }
        case .clipList:
            if arrangement.docked {
                showGaps.toggle()
            } else {
                keyboardSuspended = true
                showGaps = false
                showList = true
            }
        case .mediaDetails:
            if let clip = commandEntry?.clip { openOriginal(for: clip, page: .mediaDetails) }
        case .extractAudio:
            if let clip = commandEntry?.clip { openOriginal(for: clip, page: .extractAudio) }
        case .timecode, .find, .review, .soundLibrary, .help:
            keyboardSuspended = true
            if action != .help { player.pause() }
            sheetTick = tick
            switch action {
            case .timecode: sheet = .timecode
            case .find: sheet = .find
            case .review: sheet = .review
            case .soundLibrary: sheet = .soundLibrary
            default: sheet = .commands
            }
        }
    }
}

// The timeline badge and Find results use the same localized edit labels.
extension ClipAdjustment {
    var timelineTitleKey: String {
        switch self {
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
}
