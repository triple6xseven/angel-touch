// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit
import EditingCore

struct DynamicCaptionHostRequest: Sendable {
    let base: Project
    let candidate: Project
    let clip: Clip
    let asset: MediaAsset
    let sourceKey: EvidenceCache.Key
    let workspaceEpoch: UUID
    let revision: UUID
}

/// One ephemeral caption draft, owned by a nonmodal workspace. The host
/// rechecks validate() immediately before its existing atomic persistence
/// and Undo transaction, including after any native preparation suspension.
@MainActor final class DynamicTranscriptSession: ObservableObject {
    @Published private(set) var draft: DynamicCaptionDraft
    @Published private(set) var issue: String?
    @Published private(set) var closed = false
    private let epoch: UUID
    private let sourceKey: EvidenceCache.Key

    init(project: Project, selectedClip: UUID, workspaceEpoch: UUID,
         evidence: DirectorSpeechEvidence? = nil) throws {
        let draft = try DynamicCaptionDraft(project: project, clipID: selectedClip, evidence: evidence)
        guard let url = try? MediaPipeline.mediaURL(for: draft.asset),
              let key = EvidenceCache.key(for: url, assetID: draft.asset.id,
                                          startTicks: draft.clip.sourceStartTicks, durationTicks: draft.clip.sourceDurationTicks) else {
            throw DynamicCaptionEditError.stale
        }
        self.draft = draft; self.epoch = workspaceEpoch; self.sourceKey = key
    }

    @discardableResult func edit(revision: UUID, _ action: (inout DynamicCaptionDraft) throws -> Void) -> Bool {
        guard !closed, revision == draft.revision else { issue = DynamicCaptionEditError.stale.localizedDescription; return false }
        do {
            var next = draft
            try action(&next)
            draft = next; issue = nil; return true
        } catch { issue = error.localizedDescription; return false }
    }

    func cancel() { closed = true; issue = nil }

    func request(revision: UUID) throws -> DynamicCaptionHostRequest {
        guard !closed, revision == draft.revision, draft.changed else { throw DynamicCaptionEditError.stale }
        let candidate = try draft.applying(to: draft.base, expectedRevision: revision)
        let request = DynamicCaptionHostRequest(base: draft.base, candidate: candidate, clip: draft.clip, asset: draft.asset,
            sourceKey: sourceKey, workspaceEpoch: epoch, revision: revision)
        try validate(request, current: draft.base, workspaceEpoch: epoch)
        return request
    }

    func validate(_ request: DynamicCaptionHostRequest, current: Project, workspaceEpoch: UUID) throws {
        guard !closed, request.workspaceEpoch == epoch, workspaceEpoch == epoch,
              request.revision == draft.revision, request.base == draft.base, request.base == current,
              request.clip == draft.clip, request.asset == draft.asset, request.sourceKey == sourceKey,
              let url = try? MediaPipeline.mediaURL(for: draft.asset),
              EvidenceCache.key(for: url, assetID: draft.asset.id,
                                startTicks: draft.clip.sourceStartTicks, durationTicks: draft.clip.sourceDurationTicks) == sourceKey,
              try draft.applying(to: current, expectedRevision: request.revision) == request.candidate else {
            throw DynamicCaptionEditError.stale
        }
    }
}

/// The host supplies the single enclosing scroll surface, transport/player,
/// and atomic Apply action. No fullscreen sheet or extra player is created.
struct DynamicTranscriptPanel: View {
    @ObservedObject var session: DynamicTranscriptSession
    let onSeek: (Int64) -> Void
    let onApply: (DynamicCaptionHostRequest) -> Void
    let onClose: () -> Void
    @State private var selected: Selection?
    @State private var text = ""
    @State private var start: Int64 = 0
    @State private var end: Int64 = 0
    @State private var splitTick: Int64 = 0
    @State private var splitLeft = ""
    @State private var splitRight = ""
    @State private var style = DynamicCaptionStyle()
    @State private var allPages = true
    @State private var newText = ""
    @State private var newStart: Int64 = 0
    @State private var newEnd: Int64 = 0
    @State private var confirmingDiscard = false
    @State private var confirmingRemove = false
    @State private var pendingRemoval: Removal?
    @State private var notice: String?

    private struct Selection: Hashable { let cue: UUID; let group: UUID }
    private struct Removal { let selection: Selection; let revision: UUID }
    private var rows: [Selection] {
        session.draft.cues.flatMap { cue in
            ((try? cue.resolvedDynamicPayload())?.groups ?? []).map { Selection(cue: cue.id, group: $0.id) }
        }
    }
    private var selectedGroup: DynamicCaptionGroup? {
        guard let selected else { return nil }
        return (try? session.draft.payload(cueID: selected.cue))?.groups.first { $0.id == selected.group }
    }
    private var hasBufferEdits: Bool {
        guard let group = selectedGroup else { return false }
        return text != group.text || start != group.startTicks || end != group.endTicks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Dynamic Captions").font(.headline)
                Spacer(minLength: 4)
                Button { close() } label: { Image(systemName: "xmark.circle").frame(width: 44,height: 44) }
                    .accessibilityLabel("Close transcript")
            }
            Text("Edits affect every occurrence of this source. Nothing is saved until Apply.")
                .font(.caption2).foregroundStyle(.secondary)
            navigation
            if let selected, let group = selectedGroup { editor(selected, group: group) }
            else { Text("No caption groups yet. Enter timing manually or use local speech evidence.").font(.caption) }
            manualEntry
            styleControls
            if let error = session.issue ?? notice { Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false,vertical: true) }
            HStack {
                Button("Cancel", action: close).frame(minHeight: 44)
                Spacer(minLength: 2)
                Button("Apply") {
                    do { onApply(try session.request(revision: session.draft.revision)) }
                    catch { notice = error.localizedDescription }
                }.buttonStyle(.borderedProminent).frame(minHeight: 44)
                    .disabled(!session.draft.changed || hasBufferEdits || session.closed)
            }
        }
        .task { if selected == nil { select(rows.first) } }
        .onChange(of: session.draft.revision) { _,_ in
            if let selected, rows.contains(selected) { select(selected) } else { select(rows.first) }
        }
        .confirmationDialog("Discard uncommitted caption edits?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { session.cancel(); onClose() }
            Button("Keep editing", role: .cancel) {}
        }
        .confirmationDialog("Remove this caption group?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                guard let removal = pendingRemoval, removal.selection == selected else { return }
                pendingRemoval = nil
                session.edit(revision: removal.revision) { try $0.remove(cueID: removal.selection.cue, groupID: removal.selection.group, expectedRevision: removal.revision) }
            }
            Button("Cancel", role: .cancel) { pendingRemoval = nil }
        }
        .accessibilityIdentifier("workspace.dynamicTranscript")
    }

    private var navigation: some View {
        let list = rows
        let index = selected.flatMap { list.firstIndex(of: $0) }
        return HStack {
            Button { if let index, index > 0 { select(list[index-1]) } } label: {
                Image(systemName: "chevron.left").frame(width: 44,height: 44)
            }.accessibilityLabel("Previous caption group").disabled(hasBufferEdits || (index ?? 0) <= 0)
            Text(index.map { "\($0+1) / \(list.count)" } ?? "0 / \(list.count)")
                .font(.caption.monospacedDigit()).frame(maxWidth: .infinity)
                .accessibilityLabel("Selected caption group")
            Button { if let index, index+1 < list.count { select(list[index+1]) } } label: {
                Image(systemName: "chevron.right").frame(width: 44,height: 44)
            }.accessibilityLabel("Next caption group").disabled(hasBufferEdits || index == nil || index == list.count-1)
        }
    }

    private func editor(_ key: Selection, group: DynamicCaptionGroup) -> some View {
        let revision = session.draft.revision
        return VStack(alignment: .leading, spacing: 5) {
            Text(provenance(group)).font(.caption.weight(.semibold))
            Text("Source: \(timestamp(group.startTicks))–\(timestamp(group.endTicks))")
                .font(.caption2.monospacedDigit())
            if let observation = group.observation, group.timingEdited || group.clippedBySelection || observation.truncatedAtCaptureEnd {
                Text("Observed: \(timestamp(observation.startTicks))–\(timestamp(observation.endTicks))\(observation.truncatedAtCaptureEnd ? " · capture clipped" : "")")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let timeline = session.draft.clip.timeMap?.timelineRange(forSourceRange: group.startTicks..<group.endTicks) {
                Button("Seek montage \(timestamp(timeline.lowerBound))–\(timestamp(timeline.upperBound))") {
                    guard selected == key, revision == session.draft.revision else { return }
                    onSeek(timeline.lowerBound)
                }.frame(minHeight: 44).font(.caption)
            } else { Text("Outside this clip or below its timing resolution").font(.caption2).foregroundStyle(.secondary) }
            TextField("Correct group text", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...4).frame(minHeight: 44)
                .accessibilityLabel("Caption group text")
                .onSubmit { save(key, revision: revision) }
            DisclosureGroup("Timing · 600 ticks per second") {
                timingField("Start tick",value: $start)
                timingField("End tick",value: $end)
            }.frame(minHeight: 44)
            HStack {
                Button("Save group") { save(key,revision: revision) }.frame(minHeight: 44)
                    .disabled(!hasBufferEdits)
                Button("Reset") { select(key) }.frame(minHeight: 44).disabled(!hasBufferEdits)
                Spacer(minLength: 2)
                Button(role: .destructive) { pendingRemoval = .init(selection: key, revision: revision); confirmingRemove = true } label: {
                    Image(systemName: "trash").frame(width:44,height:44)
                }.accessibilityLabel("Remove group").disabled(hasBufferEdits)
            }.buttonStyle(.bordered)
            DisclosureGroup("Split group manually") {
                timingField("Split at source tick",value: $splitTick)
                TextField("Left text",text: $splitLeft).textFieldStyle(.roundedBorder).frame(minHeight:44)
                TextField("Right text",text: $splitRight).textFieldStyle(.roundedBorder).frame(minHeight:44)
                Button("Split at specified timing") {
                    guard selected == key else { return }
                    session.edit(revision: revision) {
                        try $0.split(cueID: key.cue,groupID: key.group,at: splitTick,leftText: splitLeft,rightText: splitRight,expectedRevision: revision)
                    }
                }.frame(minHeight:44).disabled(hasBufferEdits || splitLeft.isEmpty || splitRight.isEmpty || splitTick <= group.startTicks || splitTick >= group.endTicks)
            }.frame(minHeight:44)
        }
    }

    private var manualEntry: some View {
        DisclosureGroup("Add manual caption") {
            TextField("New group text",text: $newText).textFieldStyle(.roundedBorder).frame(minHeight:44)
            timingField("Start tick",value: $newStart)
            timingField("End tick",value: $newEnd)
            Button("Add timed group") {
                let revision = session.draft.revision
                if session.edit(revision: revision, { try $0.addManual(text: newText,start: newStart,end: newEnd,style: style,expectedRevision: revision) }) { newText = "" }
            }.frame(minHeight:44).disabled(newText.isEmpty || newEnd <= newStart || hasBufferEdits)
        }.frame(minHeight:44)
    }

    private func timingField(_ title: String, value: Binding<Int64>) -> some View {
        VStack(alignment:.leading,spacing:2) {
            Text(title).font(.caption)
            Stepper(value: value, in: 0...session.draft.asset.durationTicks, step: 12) {
                TextField(title,value:value,format:.number.grouping(.never))
                    .keyboardType(.numberPad).textFieldStyle(.roundedBorder).frame(minHeight:44)
            }.frame(minHeight:44)
        }
    }

    private var styleControls: some View {
        DisclosureGroup("Style and position") {
            Picker("Preset",selection: Binding(get: { style.preset },set: { style = .init(preset: $0) })) {
                ForEach(DynamicCaptionPreset.allCases,id:\.self) { Text($0.rawValue.capitalized).tag($0) }
            }.frame(minHeight:44)
            ColorPicker("Active text color",selection: Binding(get: {
                Color(red:Double(style.activeColor.red)/255,green:Double(style.activeColor.green)/255,blue:Double(style.activeColor.blue)/255)
            },set: { color in
                var r:CGFloat=0,g:CGFloat=0,b:CGFloat=0,a:CGFloat=0
                if UIColor(color).getRed(&r,green:&g,blue:&b,alpha:&a) {
                    func component(_ x: CGFloat) -> UInt8 { UInt8((max(0,min(1,x))*255).rounded()) }
                    style.activeColor = .init(component(r),component(g),component(b))
                }
            }),supportsOpacity:false).frame(minHeight:44)
            Picker("Animation",selection:Binding<DynamicCaptionAnimation>(get: { style.animation }, set: { style.animation = $0 })) {
                ForEach(DynamicCaptionAnimation.allCases,id:\.self) { Text($0.rawValue.capitalized).tag($0) }
            }.frame(minHeight:44)
            Stepper("Size \(style.sizePercent)%",value:$style.sizePercent,in:70...150,step:5).frame(minHeight:44)
            Stepper("Characters per line \(style.lineCharacterLimit)",value:$style.lineCharacterLimit,in:12...48).frame(minHeight:44)
            Stepper("Maximum lines \(style.maximumLines)",value:$style.maximumLines,in:1...3).frame(minHeight:44)
            Stepper("Horizontal \(style.horizontalPosition/10)%",value:$style.horizontalPosition,in:0...1000,step:50).frame(minHeight:44)
            Stepper("Vertical \(style.verticalPosition/10)%",value:$style.verticalPosition,in:0...1000,step:50).frame(minHeight:44)
            Toggle("All caption pages",isOn:$allPages).frame(minHeight:44)
            Button("Use style") {
                let revision = session.draft.revision
                let cue = allPages ? nil : selected?.cue
                session.edit(revision:revision) { try $0.setStyle(style,cueID:cue,expectedRevision:revision) }
            }.frame(minHeight:44).disabled(rows.isEmpty || (!allPages && selected == nil) || hasBufferEdits)
            Text("Placement stays inside the video safe area. Reduce Motion uses static accents in preview; choose None for static export.")
                .font(.caption2).foregroundStyle(.secondary)
        }.frame(minHeight:44)
    }

    private func select(_ key: Selection?) {
        selected = key
        guard let group = selectedGroup, let key else { text = ""; start = 0; end = 0; return }
        text = group.text; start = group.startTicks; end = group.endTicks
        splitTick = group.startTicks; splitLeft = ""; splitRight = ""
        if let payload = try? session.draft.payload(cueID:key.cue) { style = payload.style }
    }
    private func save(_ key: Selection, revision: UUID) {
        guard selected == key else { return }
        session.edit(revision:revision) { try $0.correct(cueID:key.cue,groupID:key.group,text:text,start:start,end:end,expectedRevision:revision) }
    }
    private func close() {
        if session.draft.changed || hasBufferEdits { confirmingDiscard = true }
        else { session.cancel(); onClose() }
    }
    private func provenance(_ group: DynamicCaptionGroup) -> String {
        if group.timingEdited || group.origin == .manual { return "Manual timing · no inferred words" }
        if group.origin == .legacyCue { return "Legacy cue · no word timing" }
        return group.textEdited ? "Corrected recognition group" : "Observed recognition group"
    }
    private func timestamp(_ ticks: Int64) -> String {
        let s = max(0,ticks)/600, ms = (max(0,ticks)%600)*1000/600
        return String(format:"%lld:%02lld.%03lld",s/60,s%60,ms)
    }
}
