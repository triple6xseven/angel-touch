// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Mount inside the existing workspace or sheet. The host supplies a current
/// project snapshot and applies the returned editable montage explicitly.
struct DirectorDraftPanel: View {
    @ObservedObject var session: DirectorDraftSession
    let asset: MediaAsset
    let clip: Clip
    let project: Project
    let onPreview: (DirectorRange) -> Void
    let onApply: (Project) -> Void
    /// Optional host adapter commits a complete caption-only project value
    /// through the editor's undo stack. Never send it to the montage callback.
    var onApplySpeechCaptions: ((Project, Project) -> Void)? = nil
    /// Optional host adapter, using the same global media admission lane as
    /// import, export, crop and other analysis workers. No silent auto-scan.
    var mayStartRhythmWork: (() -> Bool)? = nil
    var onPreviewRhythmMontage: ((DirectorRhythmHostRequest) -> Void)? = nil
    var onApplyRhythmMontage: ((DirectorRhythmHostRequest) -> Void)? = nil
    @State private var includeGameEvents = false
    @State private var showingRhythm = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var selected: DirectorRange?
    @State private var applyIssue: String?
    @State private var captionEdits: [UUID: String] = [:]

    private var currentSelection: Bool {
        session.snapshot?.sourceClip == clip && session.snapshot?.asset == asset
    }

    private var rhythmVisible: Bool { showingRhythm && currentSelection && mayStartRhythmWork != nil }

    private var chosen: DirectorShot? {
        session.draft?.shots.first { $0.range == selected }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(rhythmVisible ? "Beat Sync" : "Draft Plan").font(.headline)
                Spacer(minLength: 4)
                if mayStartRhythmWork != nil && currentSelection {
                    Button(rhythmVisible ? "Draft" : "Beat Sync") {
                        showingRhythm.toggle()
                    }.frame(minHeight: 44).disabled(session.isBusy)
                        .accessibilityHint("Switches review in the same editor panel")
                }
                if !rhythmVisible {
                    Button {
                        guard mayStartRhythmWork?() != false else { return }
                        session.start(asset: asset, clip: clip,
                                      options: DirectorScanOptions(beats: true, gameEvents: includeGameEvents))
                    } label: { Text("Scan").frame(minWidth: 44, minHeight: 44) }.buttonStyle(.bordered).disabled(session.isBusy || mayStartRhythmWork?() == false)
                }
            }
            if rhythmVisible, let mayStartRhythmWork {
                if let progress = session.progress {
                    EditorTaskBar(title: progress.title, completed: progress.completed,
                                  total: progress.total, cancel: session.cancel)
                }
                if let issue = session.issue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                }
                DirectorRhythmReviewPanel(session: session, project: project,
                    mayStartWork: mayStartRhythmWork, onPreviewMontage: onPreviewRhythmMontage,
                    onApply: onApplyRhythmMontage, onPreviewSource: onPreview)
                    .frame(maxHeight: verticalSizeClass == .compact ? 228 : 420)
            } else {
                baselineContent
            }
        }
        .padding(8)
        .onDisappear { session.cancel() }
        .onChange(of: clip) { _, _ in session.reconcileSource(asset: asset, clip: clip); selected = nil; showingRhythm = false }
        .onChange(of: asset) { _, _ in session.reconcileSource(asset: asset, clip: clip); selected = nil; showingRhythm = false }
        .onChange(of: session.speechCaptionDraft?.cues.map(\.id) ?? []) { _, _ in captionEdits.removeAll() }
        .onChange(of: session.revision) { _, _ in
            if session.draft?.shots.contains(where: { $0.range == selected }) != true {
                selected = session.draft?.shots.first?.range
            }
        }
    }

    private var baselineContent: some View {
        let reviewedRevision = session.revision
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack { modePicker; durationPicker }
                VStack(alignment: .leading) { modePicker; durationPicker }
            }
            Toggle("Game-event OCR (local)", isOn: $includeGameEvents)
                .font(.caption).disabled(session.isBusy)
                .accessibilityHint("Optional separate high-resolution text analysis")
            if session.mode == .talkingVideo, currentSelection, asset.captionCues == nil {
                if let raw = session.snapshot?.evidence.rawSpeech {
                    Text("\(raw.localeIdentifier ?? "Local") · \(raw.segments.count) reported segments · timing approximate")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if (session.snapshot?.evidence.scope.range.duration ?? 0) <= DirectorSpeechEvidence.maximumCaptureTicks {
                    Menu(session.snapshot?.evidence.rawSpeech == nil ? "Local speech" : "Recognize again") {
                        Button("English (US)") { session.recognizeSpeech(asset: asset, clip: clip, localeIdentifier: "en-US") }
                        Button("Russian · Русский") { session.recognizeSpeech(asset: asset, clip: clip, localeIdentifier: "ru-RU") }
                        Button("Polish · Polski") { session.recognizeSpeech(asset: asset, clip: clip, localeIdentifier: "pl-PL") }
                    }.font(.caption).frame(minHeight: 44).disabled(!session.canRecognizeSpeech || mayStartRhythmWork?() == false)
                        .accessibilityHint("Optional on-device recognition. Does not change stored captions.")
                } else {
                    Text("Local speech analysis supports source selections up to 60 seconds.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            if let notice = session.speechNotice {
                Text(notice).font(.caption2).foregroundStyle(.secondary)
            }
            if currentSelection, let captions = session.speechCaptionDraft {
                DisclosureGroup("Review captions (\(captions.cues.count))") {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(captions.cues) { cue in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Source \(seconds(cue.startTicks))–\(seconds(cue.startTicks + cue.durationTicks))s")
                                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                    TextField("Caption", text: Binding(get: { captionEdits[cue.id] ?? cue.text },
                                        set: { captionEdits[cue.id] = $0 }), axis: .vertical)
                                        .lineLimit(1...3).disabled(session.isBusy)
                                }.frame(minHeight: 44)
                            }
                        }
                    }.frame(maxHeight: 140)
                    if let onApplySpeechCaptions {
                        Text("Changes are staged until Apply captions.").font(.caption2)
                        Button("Apply captions") {
                            do {
                                let candidate = try session.captionProject(project: project, revision: reviewedRevision, edits: captionEdits)
                                onApplySpeechCaptions(project, candidate)
                                applyIssue = nil
                            } catch { applyIssue = error.localizedDescription }
                        }.buttonStyle(.bordered).disabled(session.isBusy || captionEdits.values.contains { text in
                            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > CaptionCue.maximumTextUTF8Bytes || text.utf8.contains(0)
                        })
                    } else {
                        Text("Preview only until the editor connects the caption Apply action.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }.font(.caption)
            }
            if let progress = session.progress {
                EditorTaskBar(title: progress.title, completed: progress.completed,
                              total: progress.total, cancel: session.cancel)
            }
            if let issue = session.issue ?? applyIssue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let draft = session.draft {
                HStack {
                    Text("\(draft.shots.count) shots")
                    Spacer()
                    Text("\(seconds(draft.durationTicks)) / \(draft.budget.rawValue)s")
                        .monospacedDigit()
                }.font(.caption.weight(.semibold))
                if draft.shortfallTicks > 0 {
                    Text("Short by \(seconds(draft.shortfallTicks)) s; no invented filler.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if session.isBusy || draft.mode != session.mode || draft.budget != session.budget {
                    Text("Previous draft · rebuilding").font(.caption2).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(draft.shots) { shot in
                            Button {
                                guard reviewedRevision == session.revision else { return }
                                selected = shot.range
                                if currentSelection, let snapshot = session.snapshot, DirectorEvidenceScan.isCurrent(snapshot, project: project) {
                                    onPreview(shot.range)
                                }
                            } label: {
                                row(shot, outputStart: draft.shots.prefix { $0.range != shot.range }
                                    .reduce(0) { $0 + $1.range.duration })
                            }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected == shot.range ? .isSelected : [])
                        }
                        if draft.shots.isEmpty {
                            Text("No qualifying source evidence for this mode.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(draft.selection.excluded.sorted(by: { $0.start < $1.start }), id: \.self) { range in
                            Button { session.restore(range, revision: reviewedRevision) } label: {
                                Label("Restore \(seconds(range.start))–\(seconds(range.end))s", systemImage: "arrow.uturn.backward")
                                    .font(.caption).frame(minHeight: 44)
                            }.disabled(session.isBusy)
                        }
                    }
                }
                .frame(minHeight: 70, maxHeight: 230)
                if let chosen { actions(chosen, draft: draft, reviewedRevision: reviewedRevision) }
            } else if !session.isBusy {
                Text("Scan the selected recording to propose an editable montage.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let snapshot = session.snapshot, snapshot.evidence.rawSpeech != nil,
               session.speechCaptionDraft == nil, asset.captionCues == nil {
                Text("Reported speech has no safe caption grouping; timing evidence remains protected.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let snapshot = session.snapshot {
                Text("Source scans: \(session.scanCount) · speech: \(snapshot.speechPasses) · plans: \(session.planCount)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                ForEach(snapshot.notes, id: \.self) { note in
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button("Rebuild") { session.rebuild() }
                    .buttonStyle(.bordered).disabled(session.snapshot == nil || session.isBusy)
                Spacer(minLength: 4)
                Button(mayStartRhythmWork == nil ? "Apply draft" : "Apply without soundtrack") {
                    guard currentSelection else { applyIssue = "Choose the current source and scan again."; return }
                    do { onApply(try session.montage(project: project, revision: reviewedRevision)); applyIssue = nil }
                    catch { applyIssue = "The source or draft is no longer current." }
                }.buttonStyle(.borderedProminent)
                    .disabled(!session.canApply || !currentSelection)
                    .accessibilityHint("Create a reviewed editable montage")
            }
        }
    }

    private var modePicker: some View {
        Picker("Style", selection: Binding(get: { session.mode },
                                            set: { session.choose(mode: $0, budget: session.budget) })) {
            Text("Gaming").tag(DirectorMode.gamingHighlights)
            Text("Talking").tag(DirectorMode.talkingVideo)
            Text("Cinematic").tag(DirectorMode.cinematicMusic)
        }.pickerStyle(.menu)
    }

    private var durationPicker: some View {
        Picker("Duration", selection: Binding(get: { session.budget },
                                               set: { session.choose(mode: session.mode, budget: $0) })) {
            ForEach(DirectorBudget.allCases, id: \.rawValue) { value in
                Text("\(value.rawValue)s").tag(value)
            }
        }.pickerStyle(.segmented)
    }

    private func row(_ shot: DirectorShot, outputStart: Int64) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { thumb(shot); details(shot, outputStart: outputStart) }
            VStack(alignment: .leading, spacing: 5) { thumb(shot); details(shot, outputStart: outputStart) }
        }
        .padding(5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected == shot.range ? Color.accentColor.opacity(0.13) : Color.secondary.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private func thumb(_ shot: DirectorShot) -> some View {
        DirectorShotThumbnail(asset: session.snapshot?.asset ?? asset, range: shot.range,
                              tick: shot.representativeTick, sourceKey: session.snapshot?.sourceKey)
            .frame(width: 96, height: 54)
            .accessibilityHidden(true)
    }

    private func details(_ shot: DirectorShot, outputStart: Int64) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Source \(seconds(shot.range.start))–\(seconds(shot.range.end))s")
                .font(.caption.monospacedDigit())
            Text("Montage +\(seconds(outputStart))s · approximate frame")
                .font(.caption2).foregroundStyle(.secondary)
            Text(shot.reasons.map(reason).joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func reason(_ reason: DirectorReason) -> String {
        switch reason {
        case .corroboratedActivity: return "Corroborated activity"
        case .observedEventText: return "New event text"
        case .sustainedMotion: return "Sustained motion"
        case .captionedSpeech: return "Captioned speech"
        case .observedSpeechSegment: return "Observed local speech segment"
        case .clippedCaption: return "Caption clipped at selected source boundary"
        case .clippedSpeechSegment: return "Reported speech segment clipped at analysis boundary"
        case .sourceBeat: return "Source audio accent"
        case .visualQuality: return "Measured luma"
        case .cutCandidateBoundary: return "Visual transition"
        case .userPinned: return "Pinned"
        case .eventAnchor: return "Priority event context"
        }
    }

    private func actions(_ shot: DirectorShot, draft: DirectorDraft, reviewedRevision: UUID) -> some View {
        HStack(spacing: 6) {
            Button {
                session.pin(shot.range, revision: reviewedRevision)
            } label: {
                Image(systemName: draft.selection.pinned.contains(shot.range) ? "pin.fill" : "pin")
                    .frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel(draft.selection.pinned.contains(shot.range) ? "Unpin shot" : "Pin shot")
            Menu {
                ForEach(draft.alternatives.filter { candidate in
                    !draft.shots.contains { $0.range == candidate.range }
                }) { candidate in
                    Button("\(seconds(candidate.range.start))–\(seconds(candidate.range.end))s") {
                        session.replace(shot.range, with: candidate.range, revision: reviewedRevision)
                    }
                }
            } label: { Image(systemName: "arrow.left.arrow.right").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Replace and keep alternate")
                .disabled(draft.selection.pinned.contains(shot.range))
            Button {
                session.exclude(shot.range, revision: reviewedRevision)
            } label: { Image(systemName: "minus.circle").frame(minWidth: 44, minHeight: 44) }
                .accessibilityLabel("Exclude shot")
                .disabled(draft.selection.pinned.contains(shot.range))
            Spacer(minLength: 0)
        }.buttonStyle(.plain).disabled(session.isBusy)
    }

    private func seconds(_ ticks: Int64) -> String {
        String(format: "%.2f", Double(ticks) / Double(Project.timescale))
    }
}

/// Existing 2-decoder/4MiB thumbnail cache. Request a point whose ±100ms
/// tolerated native frame remains within the selected shot; label requested
/// source time elsewhere as approximate, not an exact decoded PTS.
struct DirectorShotThumbnail: View {
    let asset: MediaAsset
    let range: DirectorRange
    let tick: Int64
    let sourceKey: EvidenceCache.Key?
    private struct Key: Hashable {
        let asset: UUID
        let range: DirectorRange
        let tick: Int64
        let source: EvidenceCache.Key?
    }
    @State private var image: CGImage?
    var body: some View {
        ZStack {
            Color.secondary.opacity(0.16)
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            else { Label("Frame unavailable", systemImage: "film").font(.caption2) }
        }
        .clipped()
        .task(id: Key(asset: asset.id, range: range, tick: tick, source: sourceKey)) {
            image = nil
            guard range.duration > 122, let key = sourceKey,
                  let url = try? MediaPipeline.mediaURL(for: asset),
                  EvidenceCache.key(for: url, assetID: asset.id, startTicks: key.startTicks,
                                    durationTicks: key.durationTicks) == key else { return }
            let requested = min(range.end - 61, max(range.start + 61, tick))
            for _ in 0..<4 {
                switch await TimelineThumbnails.load(asset: asset, sourceTick: requested) {
                case let .image(frame):
                    if !Task.isCancelled,
                       EvidenceCache.key(for: url, assetID: asset.id, startTicks: key.startTicks,
                                         durationTicks: key.durationTicks) == key { image = frame }
                    return
                case .unavailable: return
                case .busy: try? await Task.sleep(for: .milliseconds(100))
                }
                if Task.isCancelled { return }
            }
        }
    }
}
