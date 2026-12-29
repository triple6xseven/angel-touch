// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Non-modal review of independent local soundtrack evidence. The editor
/// provides a live admission check and one atomic apply/undo transaction.
struct DirectorRhythmReviewPanel: View {
    @ObservedObject var session: DirectorDraftSession
    let project: Project
    let mayStartWork: () -> Bool
    let onPreviewMontage: ((DirectorRhythmHostRequest) -> Void)?
    let onApply: ((DirectorRhythmHostRequest) -> Void)?
    let onPreviewSource: (DirectorRange) -> Void

    @State private var soundtrackID: UUID?
    private var pacing: DirectorPacing { session.pacing }
    @State private var placement: Int64 = 0
    @State private var message: String?
    @State private var selectedOriginal: DirectorRange?

    private var tracks: [Clip] {
        project.clips.filter { clip in
            guard let asset = project.assets.first(where: { $0.id == clip.assetID }) else { return false }
            return DirectorSoundtrackScope(asset: asset, clip: clip) != nil
        }
    }

    private var track: Clip? { tracks.first { $0.id == soundtrackID } }
    private var audio: MediaAsset? { project.assets.first { $0.id == track?.assetID } }
    private var cached: DirectorSoundtrackSnapshot? {
        guard let sound = session.soundtrackSnapshot, let track, let audio,
              DirectorSoundtrackScan.current(sound, asset: audio, clip: track) else { return nil }
        return sound
    }
    private var review: DirectorRhythmReview? {
        guard let review = session.rhythmReview, review.base == project,
              review.proposal.soundtrack.proposedClip.id == soundtrackID,
              review.proposal.soundtrack.draftStartTicks == placement,
              review.proposal.pacing == pacing else { return nil }
        return review
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView {
                content.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let review { reviewFooter(review) }
        }
        .onChange(of: soundtrackID) { _,_ in settingsChanged() }
        .onChange(of: placement) { _,_ in settingsChanged() }
        .onChange(of: pacing) { _,_ in settingsChanged() }
        .onChange(of: project) { _,_ in
            settingsChanged()
            if !tracks.contains(where: { $0.id == soundtrackID }) { soundtrackID = nil }
        }
        .onChange(of: session.budget) { _, budget in
            placement = min(placement, max(0, budget.ticks - 60))
        }
        .onDisappear { session.discardRhythmReview() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if tracks.isEmpty {
                Text("Import a local audio track in the editor, then choose its trimmed clip here. Forward 1×, up to 5 min.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Soundtrack", selection: $soundtrackID) {
                    Text("Choose soundtrack").tag(UUID?.none)
                    ForEach(tracks) { clip in
                        Text(trackLabel(clip)).tag(Optional(clip.id))
                    }
                }.pickerStyle(.menu).frame(minHeight: 44).disabled(session.isBusy)
                if let track, let audio {
                    ViewThatFits(in: .horizontal) {
                        HStack { modePicker; durationPicker }
                        VStack(alignment: .leading, spacing: 2) { modePicker; durationPicker }
                    }
                    Text("\(audio.filename) · source \(seconds(track.sourceStartTicks))–\(seconds(track.sourceStartTicks + track.sourceDurationTicks))s · original timeline +\(seconds(track.timelineStartTicks))s")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    Text(track.audioEnvelope?.gainPercent == 0 ? "Muted soundtrack · raw onset reference only" :
                         "Source gain \(track.audioEnvelope?.gainPercent ?? 100)% · existing fades preserved")
                        .font(.caption2).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack { pacingPicker; placementControl }
                        VStack(alignment: .leading, spacing: 2) { pacingPicker; placementControl }
                    }
                    if let cached { evidenceLabel(cached) }
                    Button(cached == nil ? "Analyze soundtrack" : "Review alignment") {
                        message = nil
                        session.reviewRhythm(project: project, soundtrack: track, asset: audio,
                            placement: placement, pacing: pacing, allowScan: cached == nil,
                            mayStartWork: mayStartWork)
                    }
                    .buttonStyle(.bordered).frame(minHeight: 44)
                    .disabled(session.isBusy || !session.canApply)
                    .accessibilityHint("Uses actual measured onsets. Reuses sound measurements when the source has not changed.")
                }
            }
            if let review { reviewDetails(review) }
            if let notice = session.rhythmNotice ?? message {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func settingsChanged() {
        session.discardRhythmReview()
        selectedOriginal = nil
        message = nil
    }

    private var modePicker: some View {
        Picker("Style", selection: Binding(get: { session.mode },
                                            set: { session.choose(mode: $0, budget: session.budget) })) {
            Text("Gaming").tag(DirectorMode.gamingHighlights)
            Text("Talking").tag(DirectorMode.talkingVideo)
            Text("Cinematic").tag(DirectorMode.cinematicMusic)
        }.pickerStyle(.menu).frame(minHeight: 44).disabled(session.isBusy)
    }

    private var durationPicker: some View {
        Picker("Duration", selection: Binding(get: { session.budget },
                                               set: { session.choose(mode: session.mode, budget: $0) })) {
            ForEach(DirectorBudget.allCases, id: \.rawValue) { value in
                Text("\(value.rawValue)s").tag(value)
            }
        }.pickerStyle(.segmented).frame(minHeight: 44).disabled(session.isBusy)
    }

    private var pacingPicker: some View {
        Picker("Pacing", selection: Binding(get: { pacing }, set: { session.choosePacing($0) })) {
            Text("Chill").tag(DirectorPacing.chill)
            Text("Balanced").tag(DirectorPacing.balanced)
            Text("Energetic").tag(DirectorPacing.energetic)
        }.pickerStyle(.menu).frame(minHeight: 44).disabled(session.isBusy)
    }

    private var placementControl: some View {
        let cap = max(0, session.budget.ticks - 60)
        let bounded = Binding<Int64>(get: { min(placement, cap) },
                                    set: { placement = max(0, min($0, cap)) })
        return Stepper("Draft audio +\(seconds(bounded.wrappedValue))s", value: bounded,
                       in: 0...cap, step: 60)
            .font(.caption.monospacedDigit()).frame(minHeight: 44).disabled(session.isBusy)
            .accessibilityHint("Moves the soundtrack placement by one tenth of a second, without trimming or resampling the source.")
    }

    private func evidenceLabel(_ sound: DirectorSoundtrackSnapshot) -> some View {
        let evidence = sound.evidence
        let status: String = {
            switch evidence.status {
            case .unavailableMeasurements: return "Measurements unavailable"
            case .noSupportedRhythm: return "No supported rhythm"
            case .observedTempoUncertain: return "Observed accents · tempo uncertain"
            case .observedCadence:
                return evidence.estimatedSourceBPM.map { String(format: "Observed cadence ≈ %.1f BPM", $0) } ?? "Tempo uncertain"
            }
        }()
        return VStack(alignment: .leading, spacing: 2) {
            Text(status).font(.caption.weight(.semibold))
            Text("\(evidence.markers.count) observed onsets · \(evidence.observedBins)/\(evidence.expectedBins) measured bins · \(session.soundtrackScanCount) scan(s)")
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            Text("Source audio evidence, not an estimate of final mixed audibility.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func reviewDetails(_ review: DirectorRhythmReview) -> some View {
        let proposal = review.proposal
        return VStack(alignment: .leading, spacing: 5) {
            if session.hasShorterRhythmOption {
                Text("Duration and alignment trade off. Choose explicitly.").font(.caption.weight(.semibold))
                ViewThatFits(in: .horizontal) {
                    HStack { priorityButton("Use longer", .prioritizeDuration, review); priorityButton("Use shorter", .shorterAligned, review) }
                    VStack { priorityButton("Use longer", .prioritizeDuration, review); priorityButton("Use shorter", .shorterAligned, review) }
                }.disabled(session.isBusy)
                if !session.rhythmPriorityConfirmed {
                    Text("Confirm one option to enable preview and Apply.").font(.caption2)
                }
            }
            Text("\(seconds(proposal.durationTicks)) / \(proposal.baseline.budget.rawValue)s · \(proposal.shots.count) shots")
                .font(.caption.weight(.semibold).monospacedDigit())
            Text("Aligned cuts: \(metrics(proposal.metrics)) · baseline: \(metrics(proposal.baselineMetrics))")
                .font(.caption2.monospacedDigit())
            Text("Tolerance ±\(milliseconds(Double(proposal.effectiveToleranceTicks))) ms")
                .font(.caption2).foregroundStyle(.secondary)
            if proposal.status == .noUsableMarkers {
                Text("No usable markers in this draft; no beat grid generated.").font(.caption2)
            }
            if !proposal.soundtrackCoversEntireDraft {
                Text("Soundtrack may not cover the whole draft; original source audio remains.").font(.caption2)
            }
            BeatStrip(columns: review.columns())
                .frame(height: 32)
                .accessibilityLabel("Observed beat and cut positions")
                .accessibilityValue(metrics(proposal.metrics))
            Text("Top blue: observed onsets · middle green: matched cuts · bottom orange: unmatched cuts")
                .font(.caption2).foregroundStyle(.secondary)
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(proposal.shots, id: \.original.range) { shot in
                    Button {
                        selectedOriginal = shot.original.range
                        guard mayStartWork(),
                              session.rhythmControlRevision(project: project, reviewRevision: review.revision) != nil else {
                            message = "Source changed or another media operation is active."
                            return
                        }
                        onPreviewSource(shot.range)
                    } label: {
                        HStack(spacing: 6) {
                            if let scan = session.snapshot {
                                DirectorShotThumbnail(asset: scan.asset, range: shot.range,
                                    tick: shot.original.representativeTick, sourceKey: scan.sourceKey)
                                    .frame(width: 72, height: 40)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Source \(seconds(shot.range.start))–\(seconds(shot.range.end))s")
                                    .font(.caption.monospacedDigit())
                                Text("Draft +\(seconds(shot.draftStartTicks))s · \(shot.range == shot.original.range ? "original window" : "rhythm-adjusted")")
                                    .font(.caption2).foregroundStyle(.secondary)
                                Text(shot.original.reasons.map(\.rawValue).joined(separator: " · "))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if proposal.baseline.selection.pinned.contains(shot.original.range) {
                                Image(systemName: "pin.fill").accessibilityLabel("Pinned")
                            }
                        }.frame(minHeight: 44)
                    }.buttonStyle(.plain)
                        .accessibilityAddTraits(selectedOriginal == shot.original.range ? .isSelected : [])
                }
            }
            if let selectedOriginal, let shot = proposal.shots.first(where: { $0.original.range == selectedOriginal }) {
                HStack {
                    Button(proposal.baseline.selection.pinned.contains(selectedOriginal) ? "Unpin" : "Pin original window") {
                        guard let revision = session.rhythmControlRevision(project: project, reviewRevision: review.revision) else { return }
                        session.pin(selectedOriginal, revision: revision)
                    }.frame(minHeight: 44)
                    Menu("Replace") {
                        ForEach(proposal.baseline.alternatives.filter { alternate in
                            !proposal.baseline.shots.contains { $0.range == alternate.range }
                        }) { alternate in
                            Button("\(seconds(alternate.range.start))–\(seconds(alternate.range.end))s") {
                                guard let revision = session.rhythmControlRevision(project: project, reviewRevision: review.revision) else { return }
                                session.replace(selectedOriginal, with: alternate.range, revision: revision)
                            }
                        }
                    }.frame(minHeight: 44).disabled(proposal.baseline.selection.pinned.contains(selectedOriginal))
                    Button("Exclude original") {
                        guard let revision = session.rhythmControlRevision(project: project, reviewRevision: review.revision) else { return }
                        session.exclude(selectedOriginal, revision: revision)
                    }
                        .frame(minHeight: 44).disabled(proposal.baseline.selection.pinned.contains(selectedOriginal))
                }
                .font(.caption).disabled(session.isBusy)
                if shot.range != selectedOriginal {
                    Text("Pinning restores the original window, then rebuilds.").font(.caption2)
                }
            }
            if let issue = review.admissionIssue {
                Text(issue.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func reviewFooter(_ review: DirectorRhythmReview) -> some View {
        HStack {
            if let onPreviewMontage, review.montage != nil {
                Button("Preview draft") {
                    do {
                        guard mayStartWork() else {
                            message = "Another media operation is active."
                            return
                        }
                        let request = try session.rhythmHostRequest(project: project, reviewRevision: review.revision)
                        onPreviewMontage(request)
                    } catch { message = error.localizedDescription }
                }.frame(minHeight: 44).disabled(session.isBusy || !session.rhythmPriorityConfirmed)
            }
            Spacer(minLength: 0)
            if let onApply {
                Button("Apply beat edit") {
                    do {
                        guard mayStartWork() else {
                            message = "Another media operation is active."
                            return
                        }
                        let request = try session.rhythmHostRequest(project: project, reviewRevision: review.revision)
                        onApply(request)
                        message = nil
                    } catch { message = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent).frame(minHeight: 44)
                .disabled(session.isBusy || review.montage == nil || !session.rhythmPriorityConfirmed)
            } else {
                Text("Preview only · editor Apply not connected").font(.caption2)
            }
        }
    }


    private func priorityButton(_ title: String, _ choice: DirectorRhythmReviewChoice,
                                _ review: DirectorRhythmReview) -> some View {
        let confirmed = session.rhythmPriorityConfirmed && review.choice == choice
        return Button {
            session.chooseRhythm(choice, project: project, reviewRevision: review.revision)
        } label: {
            Label(title, systemImage: confirmed ? "checkmark.circle.fill" : "circle")
                .font(.caption).frame(minHeight: 44)
        }.buttonStyle(.bordered).accessibilityAddTraits(confirmed ? .isSelected : [])
    }

    private func trackLabel(_ clip: Clip) -> String {
        let name = project.assets.first(where: { $0.id == clip.assetID })?.filename ?? "Audio"
        return "\(name) · lane \(clip.track) · +\(seconds(clip.timelineStartTicks))s"
    }
    private func seconds(_ ticks: Int64) -> String { String(format: "%.2f", Double(ticks)/Double(Project.timescale)) }
    private func milliseconds(_ ticks: Double) -> String { String(format: "%.1f", ticks*1000/Double(Project.timescale)) }
    private func metrics(_ value: DirectorRhythmMetrics) -> String {
        guard value.internalCuts > 0 else { return "No internal cuts" }
        let count = "\(value.matchedCuts)/\(value.internalCuts)"
        guard let mean = value.meanAbsoluteErrorTicks, let worst = value.worstAbsoluteErrorTicks else { return count }
        return "\(count), matched mean/worst \(milliseconds(mean))/\(milliseconds(Double(worst))) ms"
    }
}

/// Bounded drawing of measured positions, independent of screen width.
private struct BeatStrip: View {
    let columns: [DirectorRhythmReviewColumn]
    var body: some View {
        Canvas { context, size in
            guard !columns.isEmpty else { return }
            let width = size.width / CGFloat(columns.count)
            for column in columns {
                let x = (CGFloat(column.index) + 0.5) * width
                if column.observedBeats > 0 {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: size.height*0.29))
                    context.stroke(path, with: .color(.blue), lineWidth: max(1, width))
                }
                if column.matchedCuts > 0 {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height*0.35)); path.addLine(to: CGPoint(x: x, y: size.height*0.63))
                    context.stroke(path, with: .color(.green), lineWidth: max(2, width))
                }
                if column.unmatchedCuts > 0 {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height*0.7)); path.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(path, with: .color(.orange), lineWidth: max(2, width))
                }
            }
        }.background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
    }
}
