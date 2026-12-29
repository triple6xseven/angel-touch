// SPDX-License-Identifier: MIT
import SwiftUI
import Foundation
import EditingCore

/// Local recognition's proposed captions for one selected source interval.
/// Cues have absolute source-file timestamps, not timeline positions. The
/// controller owns merging/replacing cues in this interval and commits once.
struct CaptionReviewRequest: Identifiable {
    let id = UUID()
    let original: Clip
    let asset: MediaAsset
    let cues: [CaptionCue]
    let localeIdentifier: String
    let sourceKey: EvidenceCache.Key?

    init(original: Clip, asset: MediaAsset, cues: [CaptionCue], localeIdentifier: String,
         sourceKey: EvidenceCache.Key? = nil) {
        self.original = original
        self.asset = asset
        self.cues = cues
        self.localeIdentifier = localeIdentifier
        self.sourceKey = sourceKey
    }
}

/// Proofread the proposed text without changing originals, timing or the
/// workspace. Only Apply returns the resulting selection to the controller.
struct CaptionReview: View {
    @Environment(\.editorPalette) private var palette
    private static let maximumTextBytes = CaptionCue.maximumTextUTF8Bytes
    private static let maximumCues = CaptionCue.maximumCountPerAsset

    private struct Draft: Identifiable {
        let id = UUID() // Separate row ID even if malformed input repeats a cue ID.
        let cue: CaptionCue
        var text: String
        init(_ cue: CaptionCue) { self.cue = cue; text = cue.text }
    }

    let request: CaptionReviewRequest
    let apply: ([CaptionCue]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [Draft]
    @State private var confirmEmpty = false

    init(request: CaptionReviewRequest, apply: @escaping ([CaptionCue]) -> Void) {
        self.request = request
        self.apply = apply
        _drafts = State(initialValue: request.cues.sorted(by: { $0.startTicks < $1.startTicks }).map(Draft.init))
    }

    private var selectedRange: (start: Int64, end: Int64)? {
        let clip = request.original
        let asset = request.asset
        guard asset.id == clip.assetID, asset.kind != .image,
              clip.sourceStartTicks >= 0, clip.sourceDurationTicks > 0 else { return nil }
        let (end, overflow) = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard !overflow, end <= asset.durationTicks else { return nil }
        return (clip.sourceStartTicks, end)
    }

    private func cleanText(_ text: String) -> String {
        // Preserve internal punctuation, spaces and multiline captions. Do not
        // silently truncate a pasted overlength correction or drop a blank row.
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func textIssue(_ text: String) -> String? {
        let value = cleanText(text)
        if value.isEmpty { return "Enter caption text or remove this cue." }
        if value.utf8.contains(0) { return "Caption text cannot contain a NUL character." }
        if value.utf8.count > Self.maximumTextBytes { return "Caption text exceeds \(Self.maximumTextBytes) UTF-8 bytes." }
        return nil
    }

    private func end(of cue: CaptionCue) -> Int64? {
        guard cue.startTicks >= 0, cue.durationTicks > 0 else { return nil }
        let (end, overflow) = cue.startTicks.addingReportingOverflow(cue.durationTicks)
        return overflow ? nil : end
    }

    private func timingIssue(_ cue: CaptionCue) -> String? {
        guard let range = selectedRange, let until = end(of: cue),
              cue.startTicks >= range.start, until <= range.end else {
            return "Timestamp falls outside the selected source interval. Remove this cue."
        }
        return nil
    }

    private var reviewed: [CaptionCue]? {
        guard selectedRange != nil, drafts.count <= Self.maximumCues else { return nil }
        var result: [CaptionCue] = []
        result.reserveCapacity(drafts.count)
        var ids = Set<UUID>()
        var priorEnd: Int64?
        for draft in drafts {
            let cue = draft.cue
            guard ids.insert(cue.id).inserted, textIssue(draft.text) == nil,
                  timingIssue(cue) == nil, let until = end(of: cue),
                  priorEnd.map({ cue.startTicks >= $0 }) ?? true else { return nil }
            // The legacy proofreading sheet must not erase dynamic groups
            // or guess new timing from a changed flattened sentence. Dynamic
            // corrections use the separately revisioned transcript editor.
            if cue.dynamic != nil {
                guard draft.text == cue.text else { return nil }
                result.append(cue)
            } else {
                result.append(CaptionCue(id: cue.id, startTicks: cue.startTicks,
                                         durationTicks: cue.durationTicks, text: cleanText(draft.text)))
            }
            priorEnd = until
        }
        return result
    }

    private func timestamp(_ ticks: Int64) -> String {
        // Use the project tick clock directly; do not convert very long source
        // timestamps to floating-point or accidentally add timeline offsets.
        guard ticks >= 0 else { return "–" }
        let scale = Int64(Project.timescale)
        let seconds = ticks / scale
        let millis = (ticks % scale) * 1000 / scale
        return String(format: "%02lld:%02lld:%02lld.%03lld",
                      seconds / 3600, (seconds / 60) % 60, seconds % 60, millis)
    }

    private func sourceRange(_ cue: CaptionCue) -> String {
        guard let until = end(of: cue) else { return "Invalid source time" }
        return timestamp(cue.startTicks) + " – " + timestamp(until)
    }

    private func clipRange(_ cue: CaptionCue) -> String? {
        guard let range = selectedRange, let until = end(of: cue),
              cue.startTicks >= range.start, until <= range.end else { return nil }
        guard let map = request.original.timeMap,
              let timeline = map.timelineRange(forSourceRange: cue.startTicks..<until) else { return nil }
        return timestamp(timeline.lowerBound - map.timelineStart) + " – " + timestamp(timeline.upperBound - map.timelineStart)
    }

    private var localeName: String {
        Locale(identifier: "en").localizedString(forIdentifier: request.localeIdentifier)
            ?? request.localeIdentifier
    }

    var body: some View {
        let valid = reviewed != nil
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    summary
                    if drafts.isEmpty {
                        emptyState
                    } else {
                        ForEach($drafts) { draft in
                            row(draft)
                        }
                    }
                    if !valid {
                        Label("Check cue text, timing and overlapping or repeated cues before applying.",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Text("Apply saves editable caption cues for this source selection. In the editor, choose a styled captioned MP4, a clean MP4, or a separate SRT file. Your original media is unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.top, 4)
                }.padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .background(palette.ground)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Review captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(drafts.isEmpty ? "Apply empty" : "Apply") { submit() }
                        .disabled(!valid)
                }
            }
            .alert("Apply an empty caption selection?", isPresented: $confirmEmpty) {
                Button("Go back", role: .cancel) { }
                Button("Apply empty", role: .destructive) {
                    guard let cues = reviewed, cues.isEmpty else { return }
                    apply(cues)
                    dismiss()
                }
            } message: {
                Text("No caption cues will be kept from this selection. The original recording will not change.")
            }
        }
        .presentationDetents([.large])
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("On-device speech", systemImage: "waveform")
                .font(.caption.weight(.semibold)).foregroundStyle(palette.mint)
            Text("Review the transcript").font(.title2.bold())
            Text("Speech recognition can mishear words, especially amid gameplay or music. Correct the text or remove an unwanted cue; timing stays tied to the original recording.")
                .font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(localeName).font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Text("\(drafts.count) cues").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Text(request.asset.filename).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            if let range = selectedRange {
                Text("Source: " + timestamp(range.start) + " – " + timestamp(range.end))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "captions.bubble").font(.title2).foregroundStyle(.secondary)
            Text("No cues in this selection").font(.headline)
            Text("Cancel keeps the current workspace unchanged. Apply empty explicitly replaces this selection with no caption cues.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity).padding(18)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
    }

    private func row(_ draft: Binding<Draft>) -> some View {
        let value = draft.wrappedValue
        let issue = textIssue(value.text)
        let timeError = timingIssue(value.cue)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Source " + sourceRange(value.cue))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(palette.mint)
                    if let relative = clipRange(value.cue) {
                        Text("Clip +" + relative)
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Button(role: .destructive) {
                    drafts.removeAll { $0.id == value.id }
                } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }.buttonStyle(.plain).foregroundStyle(.red)
                    .accessibilityLabel("Remove caption at " + timestamp(value.cue.startTicks))
            }
            if value.cue.dynamic != nil {
                Text("Use Dynamic Captions to edit timed groups without losing their timing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextEditor(text: draft.text)
                .disabled(value.cue.dynamic != nil)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(5)
                .frame(minHeight: 78)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
                .accessibilityLabel("Caption text at " + timestamp(value.cue.startTicks))
            HStack(alignment: .top) {
                if let issue = issue ?? timeError {
                    Text(issue).font(.caption).foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                Text("\(cleanText(value.text).utf8.count)/\(Self.maximumTextBytes) bytes")
                    .font(.caption2.monospacedDigit()).foregroundStyle(issue == nil ? Color.secondary : Color.orange)
            }
        }.padding(11).background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
            .overlay {
                RoundedRectangle(cornerRadius: 13)
                    .strokeBorder(issue == nil && timeError == nil ? palette.hairline : Color.orange.opacity(0.65))
            }
    }

    private func submit() {
        guard let cues = reviewed else { return }
        if cues.isEmpty { confirmEmpty = true; return }
        apply(cues)
        dismiss()
    }
}
