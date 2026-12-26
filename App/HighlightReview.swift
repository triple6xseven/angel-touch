import SwiftUI
import AVKit
import EditingCore

/// A candidate with the exact source interval the editor will render. The
/// scanner's times are relative to the selected clip, not absolute asset time.
struct ReviewCandidate: Identifiable {
    let id = UUID()
    let suggestion: HighlightSuggestion
    let sourceStartTicks: Int64
    let durationTicks: Int64

    init?(_ suggestion: HighlightSuggestion, original: Clip) {
        let scale = Double(Project.timescale)
        let total = Double(original.sourceDurationTicks) / scale
        guard original.sourceDurationTicks > 0, original.sourceStartTicks >= 0,
              !original.reversed,
              suggestion.start.isFinite, suggestion.end.isFinite, suggestion.peakTime.isFinite,
              suggestion.score.isFinite, (0...1).contains(suggestion.score),
              suggestion.start >= 0, suggestion.start < suggestion.end,
              suggestion.peakTime >= suggestion.start, suggestion.peakTime < suggestion.end,
              suggestion.start < total,
              Set(suggestion.evidence.map(\.rawValue)).count >= 2 else { return nil }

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

    func clip(from original: Clip, at position: Int64) -> Clip {
        Clip(assetID: original.assetID,
             sourceStartTicks: sourceStartTicks,
             sourceDurationTicks: durationTicks,
             timelineStartTicks: position,
             track: original.track,
             reversed: false,
             visualLayout: original.visualLayout)
    }
}

struct HighlightReviewRequest: Identifiable {
    let id = UUID()
    let original: Clip
    let asset: MediaAsset
    let canvasWidth: Int
    let canvasHeight: Int
    let candidates: [ReviewCandidate]

    init?(original: Clip, asset: MediaAsset, project: Project, suggestions: [HighlightSuggestion]) {
        guard asset.kind == .video, asset.id == original.assetID, project.clips.contains(original),
              project.assets.contains(asset) else { return nil }
        let cuts = suggestions.prefix(64).compactMap { ReviewCandidate($0, original: original) }
        guard !cuts.isEmpty else { return nil }
        var nonOverlapping: [ReviewCandidate] = []
        for cut in cuts {
            guard !nonOverlapping.contains(where: {
                $0.sourceStartTicks < cut.sourceStartTicks + cut.durationTicks &&
                cut.sourceStartTicks < $0.sourceStartTicks + $0.durationTicks
            }) else { continue }
            nonOverlapping.append(cut)
        }
        guard !nonOverlapping.isEmpty else { return nil }
        self.original = original
        self.asset = asset
        self.canvasWidth = project.canvasWidth
        self.canvasHeight = project.canvasHeight
        self.candidates = nonOverlapping
    }

    /// The same native project renderer used for export and the editor. Only
    /// the selected source clip's embedded sound plays during review.
    func previewProject(_ candidate: ReviewCandidate) -> Project {
        Project(assets: [asset], clips: [candidate.clip(from: original, at: 0)],
                canvasWidth: canvasWidth, canvasHeight: canvasHeight)
    }
}

struct HighlightReview: View {
    let request: HighlightReviewRequest
    let add: ([UUID]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: UUID?
    @State private var player = AVPlayer()
    @State private var prepared: PreparedMedia?
    @State private var loading = false
    @State private var previewError: String?

    init(request: HighlightReviewRequest, add: @escaping ([UUID]) -> Void) {
        self.request = request; self.add = add
        _selectedID = State(initialValue: request.candidates.first?.id)
    }

    private var selected: ReviewCandidate? {
        request.candidates.first { $0.id == selectedID }
    }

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
                    Text("Local suggestions").font(.title2.bold())
                    Text("Potential exciting moments with matching signals. Scores rank activity, not the certainty of a kill, win or other event.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    previewPanel
                    HStack {
                        Text("Candidates").font(.headline)
                        Spacer()
                        Text("\(request.candidates.count) suggestions").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ForEach(request.candidates.indices, id: \.self) { index in
                        candidateRow(request.candidates[index], rank: index + 1)
                    }
                    Text("Adding moments appends new clips after the current timeline in source order. The original recording and edit stay untouched.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .background(EditorPalette.ground)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button { if let selectedID { append([selectedID]) } } label: {
                        Label("Add selected moment", systemImage: "plus.app")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black)
                        .disabled(selectedID == nil)
                    if request.candidates.count > 1 {
                        Button { append(request.candidates.map(\.id)) } label: {
                            Text("Add all \(request.candidates.count) moments")
                                .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.bordered)
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8).background(EditorPalette.panel)
            }
            .navigationTitle("Review highlights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
        }
        .task(id: selectedID) { await preparePreview() }
        .onDisappear { releasePreview() }
        .presentationDetents([.large])
    }

    private var previewPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Moment preview").font(.headline)
                Spacer()
                if let selected { Text(timestamp(selected.durationTicks)).font(.caption.monospacedDigit()) }
            }
            ZStack {
                Color.black
                if prepared != nil, previewError == nil, !loading {
                    VideoPlayer(player: player)
                } else {
                    VStack(spacing: 8) {
                        if loading { ProgressView() }
                        else { Image(systemName: "film").font(.title2) }
                        Text(loading ? "Preparing preview" : previewError ?? "Choose a moment")
                            .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
                    }.padding()
                }
            }.frame(height: 210).clipShape(RoundedRectangle(cornerRadius: 9))
            if let selected {
                Text("Source \(range(selected)) · current crop and source audio only")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func candidateRow(_ candidate: ReviewCandidate, rank: Int) -> some View {
        let active = candidate.id == selectedID
        let score = candidate.suggestion.score.formatted(.number.precision(.fractionLength(2)))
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
                    Text("Moment \(rank) · " + range(candidate)).font(.subheadline.monospacedDigit().weight(.semibold))
                    Text(candidate.suggestion.evidence.map(cueLabel).joined(separator: " + "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(score).font(.headline.monospacedDigit())
                    Text("Rank score").font(.caption2).foregroundStyle(.secondary)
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
    }

    @MainActor private func preparePreview() async {
        guard !Task.isCancelled else { return }
        guard let candidate = selected else { releasePreview(); return }
        // Keep only one active candidate decoder and composition.
        releasePreview()
        loading = true
        previewError = nil
        do {
            let item = try await MediaPipeline.prepare(request.previewProject(candidate))
            try Task.checkCancellation()
            guard selectedID == candidate.id else { return }
            prepared = item
            player.replaceCurrentItem(with: item.makePlayerItem())
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, selectedID == candidate.id else { return }
            previewError = error.localizedDescription
        }
        guard selectedID == candidate.id else { return }
        loading = false
    }

    @MainActor private func append(_ ids: [UUID]) {
        selectedID = nil
        releasePreview()
        add(ids)
        dismiss()
    }
}
