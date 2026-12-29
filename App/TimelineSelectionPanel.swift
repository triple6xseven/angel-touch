// SPDX-License-Identifier: MIT
import Foundation
import SwiftUI
import EditingCore

extension TimelineMarker.Color {
    var tint: SwiftUI.Color {
        switch self {
        case .mint: return .mint
        case .coral: return .orange
        case .gold: return .yellow
        case .lavender: return .purple
        }
    }
}

/// One compact entry point. The sheet never reserves extra preview height.
/// Only a host that can commit to the editor's canonical history supplies
/// applyBatch. Marking and selection do not require a media rebuild.
@MainActor
struct TimelineSelectionPanel: View {
    let project: Project
    @Binding var session: TimelineEditSession
    let playhead: () -> Int64
    let seek: (Int64) -> Void
    var selectedID: UUID? = nil
    var seekPending = false
    var applyBatch: ((TimelineBatchEditPlan) -> Void)? = nil

    @State private var showingTools = false
    @State private var error: String?
    @State private var keyboardOffset = "0"

    var body: some View {
        Button { showingTools = true } label: {
            Image(systemName: session.isSelecting ? "checkmark.rectangle.stack.fill" : "flag")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Markers, range and selection")
        .accessibilityValue("\(session.markers.count) markers, \(session.selectedIDs.count) clips selected")
        .accessibilityIdentifier("timeline.selection.open")
        .sheet(isPresented: $showingTools) {
            NavigationStack {
                Form {
                    position
                    workingRange
                    markers
                    clipSelection
                    if let applyBatch, session.isSelecting, !session.selectedIDs.isEmpty {
                        batchControls(applyBatch)
                    }
                }
                .disabled(seekPending)
                .navigationTitle("Timeline tools")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingTools = false }
                    }
                }
                .alert("Timeline tools", isPresented: Binding(
                    get: { error != nil }, set: { if !$0 { error = nil } }
                )) { Button("OK") { error = nil } } message: { Text(error ?? "") }
            }
        }
    }

    private var position: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                LabeledContent("Playhead", value: seekPending ? "Seeking" : timelineMarkerTime(playhead()))
                    .font(.subheadline.monospacedDigit())
            }
            Toggle("Snap on ruler", isOn: $session.snapEnabled)
                .accessibilityIdentifier("timeline.snap.toggle")
            HStack {
                Button { seek(session.nudge(playhead(), by: -1)) } label: {
                    Label("−1 tick", systemImage: "chevron.left").frame(minHeight: 44)
                }
                Spacer()
                Button { seek(session.nudge(playhead(), by: 1)) } label: {
                    Label("+1 tick", systemImage: "chevron.right").frame(minHeight: 44)
                }
            }
            .buttonStyle(.borderless)
        } footer: {
            Text("Snap to nearby markers, cuts and the playhead. Manual steps always move one tick (1/600 s).")
        }
    }

    private var workingRange: some View {
        Section {
            if let selectedID, let clip = project.clips.first(where: { $0.id == selectedID }) {
                Button("Mark selected clip") { try? session.markClip(clip) }
                    .accessibilityIdentifier("timeline.range.clip")
            }
            Button("Set IN at playhead") {
                do { try session.markIn(at: playhead()) }
                catch { self.error = "IN must come before OUT and the end of the project." }
            }
            .accessibilityIdentifier("timeline.range.in")
            if let tick = session.inTick { jump(to: tick, title: "IN") }
            Button("Set OUT at playhead") {
                do { try session.markOut(at: playhead()) }
                catch { self.error = "OUT must come after IN and the start of the project." }
            }
            .accessibilityIdentifier("timeline.range.out")
            if let tick = session.outTick { jump(to: tick, title: "OUT") }
            if session.inTick != nil || session.outTick != nil {
                Button("Clear range") { session.clearRange() }
            }
        } header: {
            Text("Working range")
        } footer: {
            Text("Markers and the working range are temporary. Switching layouts or closing this timeline can clear them. They leave media and export unchanged.")
        }
    }

    private func jump(to tick: Int64, title: String) -> some View {
        Button {
            seek(tick)
            showingTools = false
        } label: {
            Label("Go to \(title) · \(timelineMarkerTime(tick))", systemImage: "arrow.right.to.line")
                .frame(minHeight: 44)
        }
    }

    private var markers: some View {
        Section("Markers") {
            NavigationLink {
                TimelineNoteEditor(session: $session, marker: nil, tick: playhead())
            } label: {
                Label("Add at playhead", systemImage: "flag.badge.plus")
            }
            .accessibilityIdentifier("timeline.marker.add")
            ForEach(session.markers) { marker in
                HStack {
                    Button {
                        seek(marker.tick)
                        showingTools = false
                    } label: {
                        HStack {
                            Image(systemName: "flag.fill").foregroundStyle(marker.color.tint)
                            VStack(alignment: .leading) {
                                if !marker.note.isEmpty { Text(marker.note).lineLimit(2) }
                                Text(timelineMarkerTime(marker.tick)).font(.caption.monospacedDigit())
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Go to \(marker.color.rawValue) marker \(marker.note), \(timelineMarkerTime(marker.tick))")
                    NavigationLink {
                        TimelineNoteEditor(session: $session, marker: marker, tick: marker.tick)
                    } label: {
                        Image(systemName: "pencil").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Edit marker \(timelineMarkerTime(marker.tick))")
                    .fixedSize()
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { session.removeMarker(id: marker.id) }
                }
            }
        }
    }

    private var clipSelection: some View {
        Section {
            Toggle("Select multiple", isOn: Binding(
                get: { session.isSelecting },
                set: { enabled in
                    if enabled { session.isSelecting = true } else { session.clearSelection() }
                }
            ))
            .accessibilityIdentifier("timeline.selection.toggle")
            if session.range != nil {
                Button("Select clips touching range") {
                    session.selectRange(in: project)
                    showingTools = false
                }
            }
            Menu("Select entire track") {
                ForEach(Set(project.clips.map(\.track)).sorted(), id: \.self) { track in
                    Button("Track \(track)") {
                        session.selectTrack(track, in: project)
                        showingTools = false
                    }
                }
            }
            if session.isSelecting {
                Button("Clear selection (\(session.selectedIDs.count))") { session.clearSelection() }
            }
        } header: {
            Text("Selection")
        } footer: {
            Text("Tap clips on the timeline to toggle them. The range selects whole clips that overlap it, excluding clips starting at OUT.")
        }
    }

    private func batchControls(_ apply: @escaping (TimelineBatchEditPlan) -> Void) -> some View {
        Section("Edit selected clips") {
            TextField("Signed offset in ticks", text: $keyboardOffset)
                .keyboardType(.numbersAndPunctuation)
            Button("Move by offset") {
                guard let delta = Int64(keyboardOffset) else {
                    error = "Enter a whole number of ticks."
                    return
                }
                submit(.move(by: delta), to: apply)
            }
            Button("Duplicate after last clip on these tracks") { submit(.duplicate, to: apply) }
                .accessibilityIdentifier("timeline.batch.duplicate")
            Button("Close all gaps on selected tracks") { submit(.closeGaps, to: apply) }
            Button("Delete · leave gaps", role: .destructive) { submit(.delete, to: apply) }
            Button("Ripple delete · shift later clips", role: .destructive) { submit(.rippleDelete, to: apply) }
        }
    }

    private func submit(_ action: TimelineBatchEditPlan.Action, to apply: (TimelineBatchEditPlan) -> Void) {
        let primary = project.clips.first { $0.id == selectedID && session.selectedIDs.contains($0.id) }
            ?? project.clips.first { session.selectedIDs.contains($0.id) }
        let selection = TimelineSelection(ids: session.selectedIDs, primaryID: primary?.id, playheadTick: playhead())
        do {
            let plan = try TimelineBatchEditPlan(project: project, selection: selection, action: action)
            apply(plan)
            showingTools = false
        } catch TimelineError.overlappingClips {
            error = "A clip would overlap another clip on its track."
        } catch TimelineError.invalidTransition {
            error = "This edit would break a transition. Include both sides of the cut."
        } catch TimelineBatchEditPlan.Failure.unchanged {
            error = "The edit would leave the timeline unchanged."
        } catch {
            self.error = "Check the selected clips and timeline boundaries."
        }
    }
}

private func timelineMarkerTime(_ tick: Int64) -> String {
    let scale = Int64(Project.timescale)
    let seconds = tick / scale
    return String(format: "%lld:%02lld + %lld ticks", seconds / 60, seconds % 60, tick % scale)
}

private struct TimelineNoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var session: TimelineEditSession
    let marker: TimelineMarker?
    @State private var tick: Int64
    @State private var color: TimelineMarker.Color
    @State private var note: String
    @State private var failed = false

    init(session: Binding<TimelineEditSession>, marker: TimelineMarker?, tick: Int64) {
        _session = session
        self.marker = marker
        _tick = State(initialValue: tick)
        _color = State(initialValue: marker?.color ?? .mint)
        _note = State(initialValue: marker?.note ?? "")
    }

    var body: some View {
        Form {
            Section("Position") {
                Stepper(timelineMarkerTime(tick), value: $tick, in: 0...session.duration)
            }
            Picker("Color", selection: $color) {
                ForEach(TimelineMarker.Color.allCases, id: \.self) { value in
                    Label(value.rawValue.capitalized, systemImage: "flag.fill")
                        .foregroundStyle(value.tint)
                        .tag(value)
                }
            }
            TextField("Note", text: $note, axis: .vertical)
                .lineLimit(2...6)
            if let marker {
                Button("Delete marker", role: .destructive) {
                    session.removeMarker(id: marker.id)
                    dismiss()
                }
            }
        }
        .navigationTitle(marker == nil ? "New marker" : "Edit marker")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    do {
                        if let marker {
                            try session.updateMarker(id: marker.id, at: tick, color: color, note: note)
                        } else {
                            try session.addMarker(at: tick, color: color, note: note)
                        }
                        dismiss()
                    } catch { failed = true }
                }
                .accessibilityIdentifier("timeline.marker.save")
            }
        }
        .alert("The marker no longer fits this timeline.", isPresented: $failed) { Button("OK") {} }
    }
}

#if DEBUG
/// Interactive Xcode fixture for the pending editor handoff. Capacity one
/// keeps the single bookmark aligned to the actual ProjectHistory entry.
struct TimelineBatchFixture: View {
    @State private var history: ProjectHistory?
    @State private var plan: TimelineBatchEditPlan?
    @State private var session = TimelineEditSession()
    @State private var tick: Int64 = 120
    @State private var failure = false

    init() {
        let source = MediaAsset(filename: "fixture.mov", kind: .video, durationTicks: 1_200)
        let project = Project(assets: [source], clips: [
            Clip(assetID: source.id, sourceDurationTicks: 600, timelineStartTicks: 60),
            Clip(assetID: source.id, sourceDurationTicks: 300, timelineStartTicks: 720)
        ])
        _history = State(initialValue: try? ProjectHistory(project, capacity: 1))
    }

    var body: some View {
        if let history {
            VStack {
                Text("Count \(history.current.clips.count)")
                Text(verbatim: "Playhead \(tick) · \(session.selectedIDs.count) selected")
                    .accessibilityIdentifier("fixture.batch.bookmark")
                ForEach(history.current.clips) { clip in
                    Button("Clip at \(clip.timelineStartTicks)") { session.toggle(clip.id) }
                }
                TimelineSelectionPanel(project: history.current, session: $session,
                                       playhead: { tick }, seek: { tick = $0 }, applyBatch: { edit in
                    update { try edit.apply(to: &$0) }
                    plan = edit
                })
                if let plan {
                    Button("Undo") { update { try plan.undo(in: &$0) } }.disabled(!history.canUndo)
                    Button("Redo") { update { try plan.redo(in: &$0) } }.disabled(!history.canRedo)
                }
                if failure { Text("History mismatch") }
            }
            .onAppear { session.reconcile(with: history.current) }
        }
    }

    private func update(_ change: (inout ProjectHistory) throws -> TimelineSelection) {
        guard var staged = history else { return }
        do {
            let selection = try change(&staged)
            session.restore(selection, in: staged.current)
            tick = selection.playheadTick
            history = staged
        } catch { failure = true }
    }
}

#Preview("Timeline selection host") { TimelineBatchFixture() }
#endif
