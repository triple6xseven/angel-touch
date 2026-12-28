import SwiftUI
import AVKit
import EditingCore

/// A candidate with the exact source interval the editor will render. The
/// scanner's times are relative to the selected clip, not absolute asset time.
struct ReviewCandidate: Identifiable {
    let id = UUID()
    let suggestion: HighlightSuggestion?
    var rankScore: Double { suggestion?.score ?? 0 }
    var isPinned: Bool { suggestion == nil }
    let sourceStartTicks: Int64
    let durationTicks: Int64

    init?(_ suggestion: HighlightSuggestion, original: Clip, profile: EditingProfile = .highlights) {
        let scale = Double(Project.timescale)
        let total = Double(original.sourceDurationTicks) / scale
        guard original.sourceDurationTicks > 0, original.sourceStartTicks >= 0,
              !original.reversed,
              suggestion.start.isFinite, suggestion.end.isFinite, suggestion.peakTime.isFinite,
              suggestion.score.isFinite, (0...1).contains(suggestion.score),
              suggestion.start >= 0, suggestion.start < suggestion.end,
              suggestion.peakTime >= suggestion.start, suggestion.peakTime < suggestion.end,
              suggestion.start < total else { return nil }
        // A highlight requires independent observed cues. A retained pacing
        // interval may have no evidence at all because unknown footage stays.
        let distinctCues = Set(suggestion.evidence.map(\.rawValue))
        switch profile {
        case .highlights:
            guard distinctCues.count >= 2 else { return nil }
        case .motionPicks:
            // A separately labeled visual review has one real channel.
            // Never admit a lone motion cue into ordinary/event highlights.
            guard suggestion.evidence == [.motion] else { return nil }
        case .gameEvents:
            // Require a genuine new event-text cue and at least one separate
            // sound/motion observation; duplicate labels are not corroboration.
            guard distinctCues.count >= 2, distinctCues.count == suggestion.evidence.count,
                  suggestion.evidence.contains(.eventText),
                  suggestion.evidence.contains(.audio) || suggestion.evidence.contains(.motion)
            else { return nil }
        case .removeSilence:
            break
        }

        // Nearest tick at shared boundaries is monotonic. Outward rounding
        // adjacent non-overlapping suggestions could repeat a tick of audio.
        func offset(_ seconds: Double) -> Int64? {
            if seconds >= total { return original.sourceDurationTicks }
            let value = (seconds * scale).rounded()
            guard value.isFinite, value >= 0, value < Double(Int64.max) else { return nil }
            return min(original.sourceDurationTicks, Int64(value))
        }
        guard let start = offset(suggestion.start), let end = offset(suggestion.end),
              start < end else { return nil }
        let (absoluteStart, startOverflow) = original.sourceStartTicks.addingReportingOverflow(start)
        let (_, endOverflow) = original.sourceStartTicks.addingReportingOverflow(end)
        guard !startOverflow, !endOverflow else { return nil }
        self.suggestion = suggestion
        self.sourceStartTicks = absoluteStart
        self.durationTicks = end - start
    }

    /// An exact user-authored range, never represented as detected evidence.
    init?(pinOffsetTicks: Int64, durationTicks: Int64, original: Clip) {
        let (endOffset, offsetOverflow) = pinOffsetTicks.addingReportingOverflow(durationTicks)
        let (start, startOverflow) = original.sourceStartTicks.addingReportingOverflow(pinOffsetTicks)
        let (_, endOverflow) = original.sourceStartTicks.addingReportingOverflow(endOffset)
        guard !original.reversed, original.sourceStartTicks >= 0,
              pinOffsetTicks >= 0, durationTicks > 0, !offsetOverflow, !startOverflow, !endOverflow,
              endOffset <= original.sourceDurationTicks else { return nil }
        self.suggestion = nil
        self.sourceStartTicks = start
        self.durationTicks = durationTicks
    }

    func clip(from original: Clip, at position: Int64) -> Clip {
        // A highlight is a non-destructive source slice, like a split/trim,
        // not an import of fresh media. Retain all original clip settings,
        // especially the absolute-source audio envelope: restarting its fade
        // at each candidate boundary would change the sound of the selection
        // when previewing, exporting a montage or appending it to the editor.
        var slice = original
        slice.id = UUID()
        slice.sourceStartTicks = sourceStartTicks
        slice.sourceDurationTicks = durationTicks
        slice.timelineStartTicks = position
        slice.reversed = false
        return slice
    }
}

struct HighlightReviewRequest: Identifiable {
    let id = UUID()
    let original: Clip
    let asset: MediaAsset
    let canvasWidth: Int
    let canvasHeight: Int
    let candidates: [ReviewCandidate]
    let profile: EditingProfile
    let cacheHit: Bool
    let observationCount: Int?
    let evidenceDetail: String?
    let preferredPinOffset: Int64
    let sourceKey: EvidenceCache.Key?

    init?(original: Clip, asset: MediaAsset, project: Project, suggestions: [HighlightSuggestion],
          profile: EditingProfile = .highlights, cacheHit: Bool = false, observationCount: Int? = nil,
          evidenceDetail: String? = nil, preferredPinOffset: Int64 = 0,
          sourceKey: EvidenceCache.Key? = nil) {
        guard asset.kind == .video, asset.id == original.assetID, project.clips.contains(original),
              project.assets.contains(asset), !original.reversed, original.playbackSpeed == nil,
              original.sourceStartTicks >= 0, original.sourceDurationTicks > 0 else { return nil }
        let (sourceEnd, overflow) = original.sourceStartTicks.addingReportingOverflow(original.sourceDurationTicks)
        guard !overflow, sourceEnd <= asset.durationTicks else { return nil }
        guard suggestions.count <= 64 else { return nil }
        let cuts = suggestions.compactMap { ReviewCandidate($0, original: original, profile: profile) }
        guard !cuts.isEmpty || profile == .motionPicks else { return nil }
        // Never silently drop a KEEP interval in a pacing montage. If a
        // malformed or overlapping interval can't be represented, leave the
        // complete original alone instead of unexpectedly losing content.
        if profile == .removeSilence, cuts.count != suggestions.count { return nil }
        var nonOverlapping: [ReviewCandidate] = []
        for cut in cuts {
            let overlaps = nonOverlapping.contains(where: {
                $0.sourceStartTicks < cut.sourceStartTicks + cut.durationTicks &&
                cut.sourceStartTicks < $0.sourceStartTicks + $0.durationTicks
            })
            if overlaps {
                if profile == .removeSilence { return nil }
                continue
            }
            nonOverlapping.append(cut)
        }
        guard !nonOverlapping.isEmpty || profile == .motionPicks else { return nil }
        if profile == .removeSilence {
            nonOverlapping.sort { $0.sourceStartTicks < $1.sourceStartTicks }
            let kept = nonOverlapping.reduce(Int64.zero) { $0 + $1.durationTicks }
            guard kept < original.sourceDurationTicks else { return nil }
        }
        self.original = original
        self.asset = asset
        self.canvasWidth = project.canvasWidth
        self.canvasHeight = project.canvasHeight
        self.candidates = nonOverlapping
        self.profile = profile
        self.cacheHit = cacheHit
        self.observationCount = observationCount
        self.evidenceDetail = evidenceDetail
        self.sourceKey = sourceKey
        self.preferredPinOffset = min(original.sourceDurationTicks, max(0, preferredPinOffset))
    }

    private init(copying originalRequest: HighlightReviewRequest, candidates: [ReviewCandidate]) {
        self.sourceKey = originalRequest.sourceKey
        self.original = originalRequest.original
        self.asset = originalRequest.asset
        self.canvasWidth = originalRequest.canvasWidth
        self.canvasHeight = originalRequest.canvasHeight
        self.profile = originalRequest.profile
        self.cacheHit = originalRequest.cacheHit
        self.observationCount = originalRequest.observationCount
        self.evidenceDetail = originalRequest.evidenceDetail
        self.preferredPinOffset = originalRequest.preferredPinOffset
        self.candidates = candidates
    }

    /// Keep a manual shot alongside disjoint detected moments. Overlapping
    /// detections remain available in the base request when the pin is removed.
    func withPin(offset: Int64, duration: Int64) -> HighlightReviewRequest? {
        guard profile == .motionPicks,
              let pin = ReviewCandidate(pinOffsetTicks: offset, durationTicks: duration, original: original)
        else { return nil }
        let end = pin.sourceStartTicks + pin.durationTicks
        let disjoint = candidates.filter {
            !$0.isPinned && ($0.sourceStartTicks + $0.durationTicks <= pin.sourceStartTicks ||
                            $0.sourceStartTicks >= end)
        }
        return HighlightReviewRequest(copying: self, candidates: [pin] + disjoint)
    }

    func draftIDs(budgetTicks: Int64) -> [UUID]? {
        let durations = candidates.map(\.durationTicks)
        let scores = candidates.map(\.rankScore)
        let indices: [Int]
        if let pin = candidates.firstIndex(where: { $0.isPinned }) {
            guard let selected = HighlightDraftPlanner.selectKeeping(
                starts: candidates.map(\.sourceStartTicks), durations: durations, scores: scores,
                requiredIndex: pin, budgetTicks: budgetTicks) else { return nil }
            indices = selected
        } else {
            indices = HighlightDraftPlanner.select(durations: durations, scores: scores, budgetTicks: budgetTicks)
        }
        return indices.isEmpty ? nil : indices.map { candidates[$0].id }
    }

    func hasProjectedCaptions(ids: [UUID]) -> Bool {
        guard let captions = asset.captionCues, !captions.isEmpty else { return false }
        let wanted = Set(ids)
        return candidates.contains { candidate in
            guard wanted.contains(candidate.id) else { return false }
            let candidateEnd = candidate.sourceStartTicks + candidate.durationTicks
            return captions.contains { cue in
                let (cueEnd, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
                return !overflow && cue.durationTicks > 0 &&
                    cue.startTicks < candidateEnd && candidate.sourceStartTicks < cueEnd
            }
        }
    }

    /// Build a separate, contiguous edit using only explicitly chosen cuts.
    /// No files are copied and no workspace, history, or source clip is changed.
    func montageProject(ids: [UUID]) throws -> Project {
        let unique = Set(ids)
        let selected = candidates.filter { unique.contains($0.id) }
            .sorted { $0.sourceStartTicks < $1.sourceStartTicks }
        guard !selected.isEmpty, unique.count == ids.count, selected.count == unique.count
        else { throw MontageIssue.invalidSelection }
        var position: Int64 = 0
        var clips: [Clip] = []
        clips.reserveCapacity(selected.count)
        for candidate in selected {
            let (next, overflow) = position.addingReportingOverflow(candidate.durationTicks)
            guard !overflow, candidate.durationTicks > 0 else { throw TimelineError.rangeOverflow }
            clips.append(candidate.clip(from: original, at: position))
            position = next
        }
        let montage = Project(assets: [asset], clips: clips,
                              canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        try montage.validate()
        return montage
    }

    /// The same native project renderer used for export and the editor. Only
    /// the selected source clip's embedded sound and its existing envelope
    /// play during review; other project tracks are not mixed into this slice.
    func previewProject(_ candidate: ReviewCandidate) -> Project {
        Project(assets: [asset], clips: [candidate.clip(from: original, at: 0)],
                canvasWidth: canvasWidth, canvasHeight: canvasHeight)
    }
}

private enum MontageIssue: LocalizedError {
    case invalidSelection, destinationExists, noCaptions
    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Choose one or more valid moments for export."
        case .destinationExists: return "A temporary export destination already exists. Try exporting again."
        case .noCaptions: return "These selected moments have no projected captions to burn in. Choose clean MP4."
        }
    }
}

private struct ReviewDraft {
    let ids: [UUID]
    let durationTicks: Int64
    let budgetSeconds: Int
}

struct HighlightReview: View {
    let request: HighlightReviewRequest
    let add: (HighlightReviewRequest, [UUID]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var player = AVPlayer()
    @State private var prepared: PreparedMedia?
    @State private var loading = false
    @State private var previewError: String?
    @State private var exportTask: Task<Void, Never>?
    @State private var exporting = false
    @State private var cancelRequested = false
    @State private var exportedURL: URL?
    @State private var exportedName: String?
    @State private var exportingCaptionStyle: CaptionBurnStyle?
    @State private var previewCaptionTimeline = CaptionPreviewIndex(cues: [])
    @State private var showPreviewCaptions = true
    @State private var exportError: String?
    @State private var draft: ReviewDraft?
    @State private var draftNotice: String?
    @State private var pinnedRequest: HighlightReviewRequest?
    @State private var pinPosition: Double = 0
    @State private var pinSeconds = 3
    @State private var pinNotice: String?
    private var activeRequest: HighlightReviewRequest { pinnedRequest ?? request }
    private var pinDurationTicks: Int64 {
        min(request.original.sourceDurationTicks, Int64(pinSeconds) * Int64(Project.timescale))
    }
    private var pinOffsetTicks: Int64 {
        let available = max(0, request.original.sourceDurationTicks - pinDurationTicks)
        // The slider is normalized, avoiding huge ranges or a degenerate
        // interval for clips shorter than the requested shot.
        let fraction = min(1, max(0, pinPosition))
        if fraction >= 1 { return available }
        let rounded = (Double(available) * fraction).rounded()
        guard rounded >= 0, rounded < Double(Int64.max) else { return 0 }
        return min(available, Int64(rounded))
    }

    init(request: HighlightReviewRequest, add: @escaping (HighlightReviewRequest, [UUID]) -> Void) {
        self.request = request; self.add = add
        _selectedID = State(initialValue: request.candidates.first?.id)
        let available = max(0, request.original.sourceDurationTicks - 3 * Int64(Project.timescale))
        _pinPosition = State(initialValue: available > 0
            ? Double(min(available, request.preferredPinOffset)) / Double(available) : 0)
    }

    private var selected: ReviewCandidate? {
        activeRequest.candidates.first { $0.id == selectedID }
    }
    private var pacing: Bool { request.profile == .removeSilence }
    private var gameEvents: Bool { request.profile == .gameEvents }
    private var motionPicks: Bool { request.profile == .motionPicks }
    private var reviewTitle: String {
        if pacing { return "Review quiet gaps" }
        if motionPicks { return "Review motion picks" }
        return gameEvents ? "Review game events" : "Review highlights"
    }
    private var explanation: String {
        switch request.profile {
        case .removeSilence:
            return "Only intervals with consistently observed quiet sound and low motion are excluded. Unobserved sections stay in the proposal. This does not identify speech or silence with certainty."
        case .highlights:
            return "Potential exciting moments with matching signals. Scores rank activity, not the certainty of a kill, win or other event."
        case .motionPicks:
            return "Motion-only candidates: repeated visible activity in measured frames, even in a silent recording. They are editorial options, not verified events or a guarantee of good composition. Review the suggested 15-second draft before exporting. You can pin a quiet shot even if no motion was detected."
        case .gameEvents:
            return "Suggestions require a newly recognized game-event phrase plus sound or motion activity. The matcher has a small exact phrase list. The local text reader targets English, Russian, Polish and Ukrainian where the device supports them. Other localized wording and brief or stylized events may be missed. Scores are relative activity ranks, never proof of a kill or win."
        }
    }
    private var keptTicks: Int64 { activeRequest.candidates.reduce(.zero) { $0 + $1.durationTicks } }
    private var omittedTicks: Int64 { request.original.sourceDurationTicks - keptTicks }

    private func timestamp(_ ticks: Int64) -> String {
        // Compute minutes and tenths directly in ticks, without a floating
        // conversion that could overflow for a very long asset timestamp.
        let unit = Int64(Project.timescale)
        guard ticks >= 0 else { return "–" }
        let seconds = ticks / unit
        let tenth = (ticks % unit) * 10 / unit
        return String(format: "%lld:%02lld.%lld", seconds / 60, seconds % 60, tenth)
    }
    private func range(_ candidate: ReviewCandidate) -> String {
        timestamp(candidate.sourceStartTicks) + " – " +
        timestamp(candidate.sourceStartTicks + candidate.durationTicks)
    }
    private func cueLabel(_ evidence: HighlightEvidence) -> String {
        switch evidence {
        case .audio: return "Sound spike"
        case .motion: return "Visual activity"
        case .eventText: return "New event text"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    Text(pacing ? "Proposed shorter edit" : gameEvents ? "Game-event candidates" : motionPicks ? "Motion-only candidates" : "Local suggestions")
                        .font(.title2.bold())
                    Text(explanation).font(.subheadline).foregroundStyle(.secondary)
                    evidenceStatus
                    if motionPicks { pinPanel }
                    previewPanel
                    if pacing { pacingSummary } else { draftPanel }
                    HStack {
                        Text(pacing ? "Kept intervals" : "Candidates").font(.headline)
                        Spacer()
                        Text("\(activeRequest.candidates.count) " + (pacing ? "segments" : "shots"))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ForEach(activeRequest.candidates) { candidate in
                        candidateRow(candidate, rank: (activeRequest.candidates.firstIndex { $0.id == candidate.id } ?? 0) + 1)
                    }
                    Text(pacing
                         ? "Export makes a separate gapless MP4 of the kept intervals. Append adds the montage after your existing timeline. No original media or clips are deleted."
                         : "Export creates a separate MP4 of the chosen moments. Adding moments instead appends them after the current timeline. Your existing edit stays untouched.")
                        .font(.caption).foregroundStyle(.secondary)
                    if request.asset.captionCues?.isEmpty == false {
                        Text("Source captions stay with clips appended to the project. Export choices offer clean MP4 or Classic captions when the selected intervals contain subtitles.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .background(EditorPalette.ground)
            .disabled(exporting)
            .safeAreaInset(edge: .bottom) { reviewControls }
            .navigationTitle(reviewTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.disabled(exporting)
                }
            }
        }
        .onAppear {
            if motionPicks && draft == nil && draftNotice == nil { chooseDraft(seconds: 15) }
        }
        .task(id: selectedID) { await preparePreview() }
        .onDisappear { exportTask?.cancel(); releasePreview() }
        .interactiveDismissDisabled(exporting)
        .alert("Export failed", isPresented: Binding(get: { exportError != nil },
                                                      set: { if !$0 { exportError = nil } })) {
            Button("OK") { exportError = nil }
        } message: { Text(exportError ?? "") }
        .presentationDetents([.large])
    }

    @ViewBuilder private var evidenceStatus: some View {
        if let detail = request.evidenceDetail {
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let count = request.observationCount {
            if gameEvents {
                VStack(alignment: .leading, spacing: 5) {
                    Label(request.cacheHit ? "Reused sound/motion evidence" : "Fresh sound/motion scan",
                          systemImage: request.cacheHit ? "archivebox" : "waveform.path")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EditorPalette.mint)
                    Label("Fresh on-device text scan", systemImage: "text.viewfinder")
                        .font(.caption.weight(.semibold))
                    Text("\(count) total observations").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Label(request.cacheHit ? "Reused local evidence" : "Fresh local scan",
                          systemImage: request.cacheHit ? "archivebox" : "waveform.path")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EditorPalette.mint)
                    Spacer(minLength: 4)
                    Text("\(count) observations").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func draftDuration(_ ticks: Int64) -> String {
        let scale = Int64(Project.timescale)
        let whole = ticks / scale
        let millis = (ticks % scale) * 1000 / scale
        return String(format: "%lld.%03lld s", whole, millis)
    }

    private func chooseDraft(seconds: Int, source: HighlightReviewRequest? = nil) {
        guard !pacing, [15, 30, 60].contains(seconds) else { return }
        let budget = Int64(seconds) * Int64(Project.timescale)
        let review = source ?? activeRequest
        guard let ids = review.draftIDs(budgetTicks: budget) else {
            draft = nil
            draftNotice = "No whole shot fits this duration. Try a longer draft or choose a source range."
            return
        }
        let chosen = review.candidates.filter { ids.contains($0.id) }
        let ticks = chosen.reduce(Int64.zero) { $0 + $1.durationTicks }
        guard ticks > 0, ticks <= budget else {
            draft = nil
            draftNotice = "The draft could not fit safely. No timeline changes were made."
            return
        }
        draft = ReviewDraft(ids: chosen.map(\.id), durationTicks: ticks, budgetSeconds: seconds)
        draftNotice = nil
        selectedID = chosen.first?.id
    }

    private var pinPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Keep this shot", systemImage: "pin.fill").font(.headline)
            Text("Choose a source range to reserve in the auto draft, even if the scanner found no movement.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("Start " + timestamp(request.original.sourceStartTicks + pinOffsetTicks))
                    .font(.caption.monospacedDigit())
                Spacer()
                Menu {
                    ForEach([1, 2, 3, 5, 8], id: \.self) { seconds in
                        Button("\(seconds) s") {
                            let oldOffset = pinOffsetTicks
                            pinSeconds = seconds
                            setPinOffset(oldOffset)
                        }
                    }
                } label: {
                    Label(draftDuration(pinDurationTicks), systemImage: "timer")
                        .font(.caption.weight(.semibold)).frame(minHeight: 44)
                }.accessibilityLabel("Pinned shot duration")
            }
            Slider(value: $pinPosition, in: 0...1)
                .disabled(request.original.sourceDurationTicks <= pinDurationTicks)
                .accessibilityLabel("Pinned shot source start")
                .accessibilityValue(timestamp(request.original.sourceStartTicks + pinOffsetTicks))
                .tint(EditorPalette.mint)
            HStack {
                Button("−0.1 s") { setPinOffset(max(0, pinOffsetTicks - Int64(Project.timescale) / 10)) }
                    .disabled(pinOffsetTicks == 0)
                    .frame(minHeight: 44)
                Spacer()
                Button("+0.1 s") {
                    let available = max(0, request.original.sourceDurationTicks - pinDurationTicks)
                    let increment = min(available - pinOffsetTicks, Int64(Project.timescale) / 10)
                    setPinOffset(pinOffsetTicks + increment)
                }.disabled(pinOffsetTicks >= request.original.sourceDurationTicks - pinDurationTicks)
                    .frame(minHeight: 44)
            }.font(.caption.monospacedDigit())
            HStack {
                Button {
                    applyPin()
                } label: {
                    Label(pinnedRequest == nil ? "Pin and preview" : "Update pin", systemImage: "pin")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black)
                if pinnedRequest != nil {
                    Button("Remove pin") {
                        let budget = draft?.budgetSeconds ?? 15
                        pinnedRequest = nil
                        pinNotice = nil
                        selectedID = request.candidates.first?.id
                        chooseDraft(seconds: budget, source: request)
                    }.frame(minHeight: 44)
                }
            }
            if let pin = pinnedRequest?.candidates.first(where: { $0.isPinned }) {
                Text("Pinned: " + range(pin) + " · overlapping detections excluded from this draft.")
                    .font(.caption).foregroundStyle(EditorPalette.mint)
            }
            if let pinNotice { Text(pinNotice).font(.caption).foregroundStyle(.secondary) }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }

    private func setPinOffset(_ tick: Int64) {
        let available = max(0, request.original.sourceDurationTicks - pinDurationTicks)
        pinPosition = available > 0 ? Double(min(available, max(0, tick))) / Double(available) : 0
    }

    private func applyPin() {
        let budget = draft?.budgetSeconds ?? 15
        guard let pinned = request.withPin(offset: pinOffsetTicks, duration: pinDurationTicks),
              let pin = pinned.candidates.first(where: { $0.isPinned }) else {
            pinNotice = "This source range cannot be represented. Nothing was changed."
            return
        }
        pinnedRequest = pinned
        pinNotice = nil
        chooseDraft(seconds: budget, source: pinned)
        selectedID = pin.id
    }

    private var draftPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Auto draft", systemImage: "slider.horizontal.3")
                    .font(.headline)
                Spacer(minLength: 4)
                Menu {
                    Button("Up to 15 seconds") { chooseDraft(seconds: 15) }
                    Button("Up to 30 seconds") { chooseDraft(seconds: 30) }
                    Button("Up to 60 seconds") { chooseDraft(seconds: 60) }
                    if draft != nil {
                        Button("Clear draft") { draft = nil; draftNotice = nil }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(draft.map { "≤ \($0.budgetSeconds) s" } ?? "Choose length")
                        Image(systemName: "chevron.up.chevron.down")
                    }.font(.caption.weight(.semibold)).frame(minHeight: 44)
                }.accessibilityLabel("Choose maximum draft duration")
            }
            if let draft {
                Text("\(draft.ids.count) " + (draft.ids.count == 1 ? "whole moment" : "whole moments") +
                     " · " + draftDuration(draft.durationTicks))
                    .font(.subheadline.monospacedDigit().weight(.semibold)).foregroundStyle(EditorPalette.mint)
                Text("Included moments are marked below. Export the draft or append it to your project; no moment is cut to fit the limit.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(draftNotice ?? "Choose a maximum duration to propose a shorter edit from complete ranked moments. Review before exporting.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }

    private var pacingSummary: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Montage length").font(.caption).foregroundStyle(.secondary)
                Text(timestamp(keptTicks)).font(.title3.monospacedDigit().weight(.semibold))
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text("Quiet gaps omitted").font(.caption).foregroundStyle(.secondary)
                Text(timestamp(omittedTicks)).font(.title3.monospacedDigit().weight(.semibold))
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 11))
    }

    private var reviewControls: some View {
        VStack(spacing: 8) {
            if exporting {
                HStack(spacing: 10) {
                    ProgressView().tint(EditorPalette.mint)
                    Text(cancelRequested ? "Canceling export…" :
                         exportingCaptionStyle == nil ? "Rendering clean MP4…" : "Rendering captioned MP4…")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    Button("Cancel") {
                        cancelRequested = true
                        exportTask?.cancel()
                    }.frame(minHeight: 44).disabled(cancelRequested)
                }
            } else {
                if let url = exportedURL {
                    VStack(alignment: .leading, spacing: 5) {
                        if let exportedName {
                            Text(exportedName + " ready").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        ShareLink(item: url) {
                            Label("Share or save MP4", systemImage: "square.and.arrow.up")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black)
                    }
                }
                Menu {
                    if let draft, !pacing {
                        montageExportEntry(ids: draft.ids,
                                           name: "Auto draft · " + draftDuration(draft.durationTicks),
                                           title: "Export auto draft", icon: "sparkles")
                    }
                    montageExportEntry(ids: activeRequest.candidates.map(\.id),
                                       name: pacing ? "Kept montage" : gameEvents ? "Game events montage" : "Highlights montage",
                                       title: pacing ? "Export all kept intervals" : "Export all moments",
                                       icon: "rectangle.stack")
                    if activeRequest.candidates.count > 1, let selectedID {
                        montageExportEntry(ids: [selectedID], name: pacing ? "Selected interval" : "Selected moment",
                                           title: pacing ? "Export selected interval" : "Export selected moment", icon: "film")
                    }
                } label: {
                    Label(exportedURL == nil ? "Export selected montage" : "Export another montage", systemImage: "square.and.arrow.up")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black)
                    .disabled(activeRequest.candidates.isEmpty)
                appendControls
            }
        }.padding(.horizontal, 16).padding(.vertical, 8).background(EditorPalette.panel)
    }

    @ViewBuilder private func montageExportEntry(ids: [UUID], name: String, title: String, icon: String) -> some View {
        if activeRequest.hasProjectedCaptions(ids: ids) {
            Menu {
                Button {
                    startExport(ids: ids, name: name, captionStyle: .classic)
                } label: {
                    Label("With captions · Classic", systemImage: "captions.bubble")
                }
                Button {
                    startExport(ids: ids, name: name, captionStyle: nil)
                } label: {
                    Label("Clean MP4", systemImage: "film")
                }
            } label: {
                Label(title, systemImage: icon)
            }
        } else {
            Button { startExport(ids: ids, name: name, captionStyle: nil) } label: {
                Label(title, systemImage: icon)
            }
        }
    }

    private var appendControls: some View {
        Menu {
            if pacing {
                Button("Append kept montage") { append(activeRequest.candidates.map(\.id)) }
                if activeRequest.candidates.count > 1 {
                    Button("Append selected segment only") {
                        if let selectedID { append([selectedID]) }
                    }.disabled(selectedID == nil)
                }
            } else {
                if let draft {
                    Button("Append auto draft") { append(draft.ids) }
                }
                Button("Add selected moment") {
                    if let selectedID { append([selectedID]) }
                }.disabled(selectedID == nil)
                if activeRequest.candidates.count > 1 {
                    Button("Add all \(activeRequest.candidates.count) moments") {
                        append(activeRequest.candidates.map(\.id))
                    }
                }
            }
        } label: {
            Label("Append to timeline", systemImage: "plus.app")
                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.bordered).disabled(activeRequest.candidates.isEmpty)
    }

    private var previewPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(pacing ? "Segment preview" : "Moment preview").font(.headline)
                Spacer()
                if let selected { Text(timestamp(selected.durationTicks)).font(.caption.monospacedDigit()) }
            }
            ZStack {
                Color.black
                if prepared != nil, previewError == nil, !loading {
                    VideoPlayer(player: player) {
                        if showPreviewCaptions, !previewCaptionTimeline.isEmpty {
                            CaptionOverlay(player: player, timeline: previewCaptionTimeline, style: .classic)
                        }
                    }
                } else {
                    VStack(spacing: 8) {
                        if loading { ProgressView() }
                        else { Image(systemName: "film").font(.title2) }
                        Text(loading ? "Preparing preview" : previewError ?? (pacing ? "Choose an interval" : "Choose a moment"))
                            .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }.padding()
                }
            }.frame(height: 210).clipShape(RoundedRectangle(cornerRadius: 9))
            if let selected {
                Text("Source \(range(selected)) · current crop and clip audio settings; other tracks excluded")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !previewCaptionTimeline.isEmpty {
                Toggle("Preview Classic captions", isOn: $showPreviewCaptions)
                    .font(.caption.weight(.medium))
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func candidateRow(_ candidate: ReviewCandidate, rank: Int) -> some View {
        let active = candidate.id == selectedID
        let score = candidate.suggestion?.score.formatted(.number.precision(.fractionLength(2))) ?? "—"
        return Button {
            selectedID = candidate.id
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9).fill(active ? EditorPalette.mint.opacity(0.20) : EditorPalette.raised)
                    Image(systemName: active ? "play.circle.fill" : "play.circle")
                        .font(.title2).foregroundStyle(EditorPalette.mint)
                }.frame(width: 44, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text((candidate.isPinned ? "Pinned shot" : (pacing ? "Segment " : "Moment ") + "\(rank)") + " · " + range(candidate))
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                    Text(candidate.isPinned ? "Selected by you" : pacing ? "Kept in the shorter edit" : (candidate.suggestion?.evidence.map(cueLabel).joined(separator: " + ") ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                    if draft?.ids.contains(candidate.id) == true {
                        Label("In draft", systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.semibold)).foregroundStyle(EditorPalette.mint)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(pacing || candidate.isPinned ? timestamp(candidate.durationTicks) : score).font(.headline.monospacedDigit())
                    Text(pacing || candidate.isPinned ? "Duration" : "Rank score").font(.caption2).foregroundStyle(.secondary)
                }
            }.padding(9).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 11))
                .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(active ? EditorPalette.mint : EditorPalette.hairline) }
        }.buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    @MainActor private func releasePreview() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        prepared = nil
        previewCaptionTimeline = CaptionPreviewIndex(cues: [])
        loading = false
    }

    @MainActor private func preparePreview() async {
        guard !Task.isCancelled, !exporting else { return }
        guard let candidate = selected else { releasePreview(); return }
        // Keep only one active candidate decoder and composition.
        releasePreview()
        loading = true
        previewError = nil
        do {
            let preview = activeRequest.previewProject(candidate)
            let captions = try CaptionTimeline.projected(project: preview)
            let item = try await MediaPipeline.prepare(preview)
            try Task.checkCancellation()
            guard selectedID == candidate.id, !exporting else { return }
            previewCaptionTimeline = CaptionPreviewIndex(cues: captions)
            prepared = item
            player.replaceCurrentItem(with: item.makePlayerItem())
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, selectedID == candidate.id, !exporting else { return }
            previewError = error.localizedDescription
        }
        guard selectedID == candidate.id else { return }
        loading = false
    }

    @MainActor private func startExport(ids: [UUID], name: String, captionStyle: CaptionBurnStyle?) {
        guard !exporting, exportTask == nil else { return }
        let prior = selectedID
        exporting = true
        exportingCaptionStyle = captionStyle
        cancelRequested = false
        // Cancel the candidate preview task before preparing a second composition.
        selectedID = nil
        releasePreview()
        exportTask = Task {
            let fm = FileManager.default
            let folder = fm.temporaryDirectory
                .appendingPathComponent("ZXC-Montage-" + UUID().uuidString, isDirectory: true)
            let url = folder.appendingPathComponent(captionStyle == nil ? "ZXC-Montage-Clean.mp4" : "ZXC-Montage-Captioned.mp4")
            var ownsFolder = false
            var published = false
            defer {
                if ownsFolder && !published { try? fm.removeItem(at: folder) }
                exporting = false
                exportingCaptionStyle = nil
                cancelRequested = false
                selectedID = prior
                exportTask = nil
            }
            do {
                let montage = try activeRequest.montageProject(ids: ids)
                let plan: CaptionBurnPlan?
                if let style = captionStyle {
                    guard let captionPlan = try CaptionBurnPlan.make(project: montage, style: style)
                    else { throw MontageIssue.noCaptions }
                    plan = captionPlan
                } else { plan = nil }
                // Never remove a preexisting destination. This attempt owns only
                // the fresh directory it successfully creates.
                guard !fm.fileExists(atPath: folder.path) else { throw MontageIssue.destinationExists }
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                ownsFolder = true
                let render = try await MediaPipeline.prepare(montage, fullResolutionStills: true)
                try Task.checkCancellation()
                try await MediaPipeline.export(render, to: url, captionPlan: plan)
                try Task.checkCancellation()
                // MediaPipeline validates the actual muxed MP4 before returning.
                // Keep successful temporary exports alive for the share sheet;
                // do not delete a file while a share provider may still read it.
                exportedURL = url
                exportedName = name + (captionStyle.map { " · Captioned (" + $0.rawValue.capitalized + ")" } ?? " · Clean MP4")
                published = true
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { exportError = error.localizedDescription }
            }
        }
    }

    @MainActor private func append(_ ids: [UUID]) {
        guard !exporting else { return }
        selectedID = nil
        releasePreview()
        add(activeRequest, ids)
        dismiss()
    }
}
