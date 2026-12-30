// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import UIKit
import QuickLook
import EditingCore

private typealias StudioCopy = ExportStudioText

/// Use the same controls and VoiceOver order at larger text sizes. In a
/// compact editor, a vertical action group keeps translated buttons legible.
private struct ExportAdaptiveRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    let spacing: CGFloat?
    let content: Content

    init(spacing: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        let layout = size >= .xxLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: spacing))
        layout { content }
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
    }
}

/// A label belongs to one verification pass. The original can change without
/// changing a job ID, and the same open sheet can observe a different edit.
struct ExportSourceCheck: Equatable {
    let active: Bool
    private let revision: UUID
    private let candidates: Set<UUID>
    private let waiting: Set<UUID>

    @MainActor
    init(queue: BackgroundMovieQueue, active: Bool, isCurrent: (BackgroundExportSnapshot) -> Bool) {
        self.active = active && queue.ready
        revision = queue.sourceRevision
        candidates = Set(queue.jobs.filter { isCurrent($0.snapshot) }.map(\.id))
        waiting = Set(queue.jobs.filter { $0.status.active || $0.status.queued }.map(\.id))
    }

    @MainActor
    func verifiedIDs(queue: BackgroundMovieQueue, isCurrent: (BackgroundExportSnapshot) -> Bool) async -> Set<UUID> {
        guard active else { return [] }
        var matches = Set<UUID>()
        for job in queue.jobs where candidates.contains(job.id) {
            guard !Task.isCancelled, revision == queue.sourceRevision else { return [] }
            // This passive check must not trigger another pass on failure.
            do { try await ExportFileStamp.verifyOffMain(job) }
            catch { continue }
            matches.insert(job.id)
        }
        guard !Task.isCancelled, self == Self(queue: queue, active: active, isCurrent: isCurrent) else { return [] }
        return matches
    }
}

struct ExportStudioView: View {
    @ObservedObject var queue: BackgroundMovieQueue
    let resumeStaged: (() -> Bool)?
    let isCurrent: (BackgroundExportSnapshot) -> Bool

    init(queue: BackgroundMovieQueue, resumeStaged: (() -> Bool)? = nil,
         isCurrent: @escaping (BackgroundExportSnapshot) -> Bool) {
        self.queue = queue
        self.resumeStaged = resumeStaged
        self.isCurrent = isCurrent
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    private struct FormatRequest: Identifiable {
        let id = UUID()
        let source: ExportJob?
    }
    @State private var request: FormatRequest?
    @State private var deleting: UUID?
    @State private var sharing: BackgroundMovieReceipt?
    @State private var previewURL: URL?
    @State private var confirmStop = false
    @State private var recover = false
    @State private var resumeBlocked = false
    @State private var checkedSources: (request: ExportSourceCheck, ids: Set<UUID>)?
    @Environment(\.scenePhase) private var scene

    private var waiting: [ExportJob] { queue.jobs.filter { $0.status.active || $0.status.queued } }
    private var history: [ExportJob] { queue.jobs.filter { !$0.status.active && !$0.status.queued }.reversed() }

    var body: some View {
        let check = ExportSourceCheck(queue: queue, active: scene == .active, isCurrent: isCurrent)
        let currentSources: Set<UUID> = checkedSources?.request == check ? (checkedSources?.ids ?? []) : []
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if queue.ready {
                        controls
                    } else if queue.needsRecovery {
                        recovery
                    } else if queue.loading || queue.running {
                        ExportAdaptiveRow {
                            ProgressView(StudioCopy.string("Opening saved exports"))
                            if queue.running, let id = queue.attempt {
                                Button(StudioCopy.string("Cancel")) { queue.cancel(attempt: id) }.frame(minHeight: 44)
                                    .accessibilityIdentifier("export.cancel")
                            }
                        }
                    } else if queue.issue != nil {
                        Button(StudioCopy.string("Try opening exports again")) { Task { await queue.loadIfNeeded() } }
                            .frame(minHeight: 44)
                    }
                    if let issue = queue.issue {
                        ExportAdaptiveRow {
                            Text(StudioCopy.string(issue)).font(.footnote)
                            Spacer()
                            if queue.ready {
                                Button(StudioCopy.string("Dismiss")) { queue.dismissIssue() }.frame(minHeight: 44)
                            }
                        }
                    }
                    if !waiting.isEmpty {
                        Text(StudioCopy.format("Queue · %lld", Int64(waiting.count))).font(.headline)
                        if !queue.running {
                            if let resumeStaged, queue.ready {
                                Button {
                                    resumeBlocked = !resumeStaged()
                                } label: {
                                    Label(StudioCopy.string("Start queued exports"),systemImage:"play.fill")
                                        .frame(maxWidth:.infinity,minHeight:44)
                                }.buttonStyle(.borderedProminent)
                                    .disabled(queue.state.paused || scene != .active)
                                    .accessibilityIdentifier("export.start.queued")
                                Text(StudioCopy.string("Start the saved jobs without exporting your open timeline again."))
                                    .font(.footnote).foregroundStyle(.secondary)
                                if resumeBlocked {
                                    Text(StudioCopy.string("Finish the current media task and try again."))
                                        .font(.footnote).foregroundStyle(.orange)
                                }
                            } else {
                                Text(StudioCopy.string("Your next background MP4 starts these jobs first. A retry of that exact project version and format counts as the requested export."))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(waiting) { job in row(job, current: currentSources.contains(job.id)) }
                    }
                    if !history.isEmpty {
                        Text(StudioCopy.string("History")).font(.headline)
                        ForEach(history) { job in row(job, current: currentSources.contains(job.id)) }
                    }
                    if queue.ready && !queue.running { ExportRecoveryList(queue: queue) }
                    Text(StudioCopy.string("Full timelines only. Up to 1080p, six pending jobs, twelve entries and 2 GiB of saved movies. Use regular Export for larger canvases. iOS may stop long exports in the background."))
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding().frame(maxWidth: 620).frame(maxWidth: .infinity)
            }
            .background(palette.ground.ignoresSafeArea())
            .navigationTitle(StudioCopy.string("Export Studio"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(StudioCopy.string("Done")) { dismiss() } } }
            .task { if await queue.loadIfNeeded() { queue.refresh() } }
            .task(id: check) {
                checkedSources = nil
                guard check.active else { return }
                queue.refresh()
                let matches = await check.verifiedIDs(queue: queue, isCurrent: isCurrent)
                if !Task.isCancelled { checkedSources = (check, matches) }
            }
            .sheet(item: $request) { choice in
                ExportFormatsView(queue: queue, source: choice.source)
            }
            .sheet(item: $sharing) { receipt in ExportShareSheet(url: receipt.url) }
            .quickLookPreview($previewURL)
            .confirmationDialog(StudioCopy.string("Delete this local MP4 and its history entry?"), isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { id in
                Button(StudioCopy.string("Delete local export"), role: .destructive) { queue.removeReceipt(id) }
                Button(StudioCopy.string("Cancel"), role: .cancel) {}
            } message: { _ in
                Text(StudioCopy.string("Your project, original media and copies saved in Photos stay intact."))
            }
        }.preferredColorScheme(.dark)
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(StudioCopy.string("Saved queue unavailable"), systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text(StudioCopy.string("Keep the existing journal and movies, then start with an empty queue. Saved projects and originals stay unchanged."))
                .font(.footnote).foregroundStyle(.secondary)
            Button(StudioCopy.string("Preserve and restart queue")) { recover = true }
                .frame(minHeight: 44)
                .accessibilityIdentifier("export.recover")
                .confirmationDialog(StudioCopy.string("Keep a backup and start a new export queue?"), isPresented: $recover,
                                    titleVisibility: .visible) {
                    Button(StudioCopy.string("Preserve and restart")) { queue.preserveAndRestart() }
                    Button(StudioCopy.string("Cancel"), role: .cancel) {}
                } message: {
                    Text(StudioCopy.string("The previous history and presets will not appear in the new queue. The original journal and movies stay on this device."))
                }
        }
        .padding().background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(StudioCopy.string("Next background export"), systemImage: "film.stack").font(.headline)
            Text(queue.nextPresets.map(StudioCopy.preset).joined(separator: "  ·  "))
                .font(.subheadline).foregroundStyle(palette.mint)
            Button {
                request = FormatRequest(source: nil)
            } label: {
                Label(StudioCopy.string("Choose formats"), systemImage: "rectangle.3.group")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }.buttonStyle(.bordered).accessibilityIdentifier("export.formats")
            Text(StudioCopy.string("Choose formats here, then select Clean MP4 or Captioned MP4 in background from the editor’s Export menu. Formats reset to Original after each batch."))
                .font(.footnote).foregroundStyle(.secondary)
            if queue.state.freeSlots < queue.nextPresets.count && !queue.running {
                Text(StudioCopy.string("Choose fewer formats or remove an entry to make room for the next export."))
                    .font(.footnote).foregroundStyle(.orange)
            }
            if !queue.running && !waiting.isEmpty {
                Text(StudioCopy.format("Available staging slots · %lld. The next export has reserved space in the queue.",
                                       Int64(queue.availableStageSlots)))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if queue.stopping {
                ProgressView(StudioCopy.string("Stopping export"))
            } else if (queue.running && !waiting.isEmpty) || queue.state.paused {
                Button { queue.pause(!queue.state.paused) } label: {
                    Label(StudioCopy.string(queue.state.paused
                          ? (queue.running ? "Resume queue" : "Allow the next background export")
                          : "Pause after current job"), systemImage: queue.state.paused ? "play.fill" : "pause.fill")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("export.pause")
                    .accessibilityHint(StudioCopy.string(queue.state.paused
                        ? (queue.running ? "Continue with the waiting movies." : "Start the next MP4 from the editor’s Export menu.")
                        : "The current movie will finish before the queue pauses."))
            }
            if queue.running, !queue.stopping, waiting.contains(where: { $0.status.queued }) {
                Button(StudioCopy.string("Stop batch"), role: .destructive) { confirmStop = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("export.stop.batch")
                    .confirmationDialog(StudioCopy.string("Stop this batch?"), isPresented: $confirmStop, titleVisibility: .visible) {
                        Button(StudioCopy.string("Stop batch"), role: .destructive) {
                            queue.cancel(reason: "Batch stopped. Queue a retry for the movies you still want.")
                        }
                        Button(StudioCopy.string("Keep batch"), role: .cancel) {}
                    } message: {
                        Text(StudioCopy.string("The active export will be cancelled and waiting jobs will become interrupted. Completed movies and originals are safe."))
                    }
            }
        }.padding().background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ job: ExportJob, current: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ExportAdaptiveRow {
                Text(verbatim: job.title).font(.headline).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                Spacer(minLength: 4)
                Text(StudioCopy.status(job.status)).font(.caption.bold())
                    .foregroundStyle(job.status == .completed ? palette.mint : palette.lavender)
            }
            Text((job.completed ?? job.created).formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
            Text(StudioCopy.preset(job.preset) + " · " + StudioCopy.string(
                job.snapshot.captionStyle == nil ? "Clean MP4" : "Captioned MP4"))
                .font(.subheadline.weight(.medium))
            Text(StudioCopy.string(current ? "Current source snapshot" : "Saved source snapshot"))
                .font(.caption).foregroundStyle(.secondary)
            if let message = job.message {
                Text(StudioCopy.string(message)).font(.footnote)
            } else if job.status.retryable {
                Text(StudioCopy.string("A retry uses the saved edit. Later changes stay in your project."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if job.status.active {
                ExportAdaptiveRow {
                    ProgressView().controlSize(.small)
                    Text(stage(job.status)).font(.footnote)
                    Spacer()
                    Button(StudioCopy.string("Cancel")) { queue.cancel(attempt: job.id) }.frame(minHeight: 44)
                        .accessibilityIdentifier("export.cancel")
                }
            } else if let file = job.result {
                result(job, file)
            } else {
                if job.status.queued { reorder(job) }
                ExportAdaptiveRow {
                    if job.status.retryable {
                        Button(StudioCopy.string("Queue retry")) { _ = queue.retry(job.id) }
                            .frame(minHeight: 44).disabled(queue.stopping)
                            .accessibilityIdentifier("export.retry")
                            .accessibilityHint(StudioCopy.string("Reuses the original files and the saved edit."))
                    }
                    Spacer()
                    Button(StudioCopy.string("Remove"), role: .destructive) { queue.remove(job.id) }.frame(minHeight: 44)
                }
            }
            Button {
                request = FormatRequest(source: job)
            } label: {
                Label(StudioCopy.string("More formats from this snapshot"), systemImage: "plus.square.on.square")
                    .font(.subheadline).frame(minHeight: 44)
            }.disabled(queue.stopping).accessibilityIdentifier("export.variants")
        }.padding(14).background(palette.raised, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func reorder(_ job: ExportJob) -> some View {
        let pending = queue.jobs.filter { $0.status.queued }
        if pending.count > 1, let index = pending.firstIndex(where: { $0.id == job.id }) {
            // Capture the rendered pair here. Looking up neighbours inside the
            // button action would let a late tap target a different movie.
            let previous = index > 0 ? pending[index - 1].id : nil
            let next = index + 1 < pending.count ? pending[index + 1].id : nil
            let position = StudioCopy.format("Waiting %lld of %lld", Int64(index + 1), Int64(pending.count))
            let preset = StudioCopy.preset(job.preset)
            HStack(spacing: 8) {
                Text(position).font(.footnote.monospacedDigit())
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    if let previous { queue.swapWaiting(earlier: previous, later: job.id) }
                } label: {
                    Image(systemName: "arrow.up").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(previous == nil || queue.stopping)
                .accessibilityLabel(StudioCopy.format("Move %@ up in the queue", preset))
                .accessibilityValue(Text(verbatim: "\(job.title) · \(position)"))
                .accessibilityIdentifier("export.move.up.\(index + 1)")
                Button {
                    if let next { queue.swapWaiting(earlier: job.id, later: next) }
                } label: {
                    Image(systemName: "arrow.down").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(next == nil || queue.stopping)
                .accessibilityLabel(StudioCopy.format("Move %@ down in the queue", preset))
                .accessibilityValue(Text(verbatim: "\(job.title) · \(position)"))
                .accessibilityIdentifier("export.move.down.\(index + 1)")
            }
        }
    }

    private func stage(_ status: ExportJob.Status) -> String {
        switch status {
        case .preparing: StudioCopy.string("1 of 3 · Preparing timeline")
        case .rendering: StudioCopy.string("2 of 3 · Encoding MP4")
        default: StudioCopy.string("3 of 3 · Checking file")
        }
    }

    private func result(_ job: ExportJob, _ file: ExportFileInfo) -> some View {
        let bytes = ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file)
        let duration = file.seconds.formatted(.number.precision(.fractionLength(2)))
        return VStack(alignment: .leading, spacing: 6) {
            Text(StudioCopy.format("%@ · %@ s · %@ · %@", "\(file.width)×\(file.height)", duration, bytes, file.codec))
                .font(.footnote.monospacedDigit())
            Text(StudioCopy.string(file.hasAudio ? "Audio track present" : "No audio track"))
                .font(.caption).foregroundStyle(.secondary)
            Button {
                previewURL = queue.verifiedReceipt(job.id)?.url
            } label: {
                Label(StudioCopy.string("Play exported movie"), systemImage: "play.rectangle")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }.buttonStyle(.bordered).accessibilityIdentifier("export.preview")
            ExportAdaptiveRow(spacing: 12) {
                Button { sharing = queue.verifiedReceipt(job.id) } label: {
                    Label(StudioCopy.string("Share"), systemImage: "square.and.arrow.up").frame(minHeight: 44)
                }
                Button { Task { await queue.saveToPhotos(job.id) } } label: {
                    Group {
                        if queue.saving == job.id { ProgressView().accessibilityLabel(StudioCopy.string("Saving to Photos")) }
                        else { Text(StudioCopy.string(queue.saved == job.id ? "Saved to Photos" : "Save to Photos")) }
                    }.frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.disabled(queue.saving != nil || queue.saved == job.id)
                Spacer(minLength: 0)
                Button(role: .destructive) { deleting = job.id } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }.accessibilityLabel(StudioCopy.string("Delete local export")).disabled(queue.saving == job.id)
            }.font(.subheadline)
        }
    }
}

/// Movies with a durable certificate but without a matching journal entry.
/// Keep these separate. They are never presented as the current project's work.
private struct ExportRecoveryList: View {
    @ObservedObject var queue: BackgroundMovieQueue
    @Environment(\.scenePhase) private var scene
    @State private var films: [ExportStorageMovie] = []
    @State private var failed = false
    @State private var deleting: ExportStorageMovie?
    @State private var sharing: ExportStorageMovie?
    @State private var preview: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if failed {
                Text(StudioCopy.string("Some preserved movies could not be checked. Try again after unlocking your device."))
                    .font(.footnote).foregroundStyle(.secondary)
                Button(StudioCopy.string("Check preserved movies again")) { Task { await scan() } }.frame(minHeight: 44)
            }
            if !films.isEmpty {
                Text(StudioCopy.string("Preserved movies")).font(.headline)
                Text(StudioCopy.string("These verified files were saved outside the current history. You can play them, save a copy or free space."))
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(films) { movie in
                    VStack(alignment: .leading) {
                        Text(movie.completed.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline.weight(.medium))
                        let size = ByteCountFormatter.string(fromByteCount: movie.result.bytes, countStyle: .file)
                        Text(verbatim: "\(movie.result.width)×\(movie.result.height) · \(size) · \(movie.result.codec)")
                            .font(.caption.monospacedDigit())
                        ExportAdaptiveRow(spacing: 18) {
                            Button(StudioCopy.string("Play")) { preview = queue.verifiedRecovery(movie) }.frame(minHeight: 44)
                            Button(StudioCopy.string("Share")) {
                                if queue.verifiedRecovery(movie) != nil { sharing = movie }
                            }.frame(minHeight: 44)
                            Spacer()
                            Button(role: .destructive) { deleting = movie } label: {
                                Image(systemName: "trash").frame(width: 44, height: 44)
                            }.accessibilityLabel(StudioCopy.string("Delete preserved movie"))
                        }
                    }
                    Divider()
                }
            }
        }
        .task(id: scene) { if scene == .active { await scan() } }
        .quickLookPreview($preview)
        .sheet(item: $sharing) { movie in ExportShareSheet(url: movie.url) }
        .confirmationDialog(StudioCopy.string("Delete this preserved MP4 from the device?"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { movie in
            Button(StudioCopy.string("Delete preserved movie"), role: .destructive) {
                if queue.removeRecovery(movie) { films.removeAll { $0.id == movie.id } }
            }
            Button(StudioCopy.string("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(StudioCopy.string("Save a copy first if you need it. This action cannot be undone."))
        }
    }

    private func scan() async {
        do {
            let checked = try await queue.recoveryList()
            guard !Task.isCancelled else { return }
            films = checked
            failed = false
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

private struct ExportShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ExportFormatsView: View {
    @ObservedObject var queue: BackgroundMovieQueue
    let source: ExportJob?
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<ExportPreset> = []
    @State private var name = ""
    @State private var width = "720"
    @State private var height = "1280"
    @State private var preview: ExportPreset?

    private var all: [ExportPreset] { ExportPreset.standard + queue.state.presets }
    private var batch: [ExportPreset] { all.filter { selected.contains($0) } }
    private var slots: Int { source == nil ? queue.state.freeSlots : queue.availableStageSlots }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(all, id: \.self) { preset in
                        ExportAdaptiveRow {
                            Button {
                                if !selected.insert(preset).inserted { selected.remove(preset) }
                            } label: {
                                Label(StudioCopy.preset(preset), systemImage: selected.contains(preset) ? "checkmark.circle.fill" : "circle")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(selected.contains(preset) ? .isSelected : [])
                            Text(size(preset)).font(.caption.monospacedDigit())
                            if source != nil && !queue.running {
                                Button { preview = preset } label: {
                                    Image(systemName: "eye").frame(width: 44, height: 44)
                                }.accessibilityLabel(StudioCopy.format("Preview %@", StudioCopy.preset(preset)))
                            }
                            if queue.state.presets.contains(preset) {
                                Button(role: .destructive) {
                                    queue.forget(preset)
                                    selected.remove(preset)
                                } label: { Image(systemName: "trash").frame(width: 44, height: 44) }
                                    .accessibilityLabel(StudioCopy.format("Remove preset %@", StudioCopy.preset(preset)))
                            }
                        }.buttonStyle(.borderless)
                    }
                } header: {
                    Text(source.map { StudioCopy.format("Captured · %@", $0.title) }
                         ?? StudioCopy.string("Next background MP4"))
                } footer: {
                    Text(StudioCopy.string("Each output rebuilds the timeline at the selected size. Pictures and crops fit with borders. Webcam stacks fill each frame. Check framing in the editor before capture. The existing MP4 encoder controls quality."))
                }
                if let preview, let source, !queue.running {
                    Section(StudioCopy.string("First picture · without caption overlay")) {
                        ExportFirstFrame(queue: queue, job: source, preset: preview).id(preview)
                    }
                }
                Section(StudioCopy.string("Save a size")) {
                    TextField(StudioCopy.string("Preset name"), text: $name)
                    ExportAdaptiveRow {
                        TextField(StudioCopy.string("Width"), text: $width).keyboardType(.numberPad).accessibilityLabel(StudioCopy.string("Width in pixels"))
                        Text(verbatim: "×").accessibilityHidden(true)
                        TextField(StudioCopy.string("Height"), text: $height).keyboardType(.numberPad).accessibilityLabel(StudioCopy.string("Height in pixels"))
                    }
                    Button(StudioCopy.string("Save preset")) {
                        if queue.savePreset(name, width: Int(width) ?? 0, height: Int(height) ?? 0) { name = "" }
                    }.frame(minHeight: 44)
                }
                if let issue = queue.issue { Text(StudioCopy.string(issue)).font(.footnote) }
                if batch.count > slots || slots == 0 {
                    Text(StudioCopy.format("Available slots · %lld. Choose fewer formats or remove an entry first.", Int64(slots)))
                        .font(.footnote).foregroundStyle(.orange)
                }
                if source != nil && !queue.running {
                    Text(StudioCopy.string("Staged variants will run first when you start your next background MP4 from the editor."))
                        .font(.footnote)
                }
            }
            .navigationTitle(StudioCopy.string("Export formats")).navigationBarTitleDisplayMode(.inline)
            .onAppear { selected = source == nil ? Set(queue.nextPresets) : [] }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(StudioCopy.string("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(StudioCopy.format(source == nil ? "Use %lld" : "Queue %lld", Int64(batch.count))) {
                        if let source {
                            guard queue.enqueue(source.snapshot, presets: batch, expectedIdentity: source.sourceIdentity) else { return }
                        } else { queue.nextPresets = batch }
                        dismiss()
                    }.disabled(batch.isEmpty || batch.count > slots).accessibilityIdentifier("export.apply")
                }
            }
        }
    }

    private func size(_ preset: ExportPreset) -> String {
        if let width = preset.width, let height = preset.height { return "\(width)×\(height)" }
        return StudioCopy.string("Canvas")
    }
}

private struct ExportFirstFrame: View {
    let queue: BackgroundMovieQueue
    let job: ExportJob
    let preset: ExportPreset
    @State private var image: CGImage?
    @State private var errorText: String?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 260)
            } else if let errorText { Text(StudioCopy.string(errorText)) }
            else { ProgressView().accessibilityLabel(StudioCopy.string("Preparing preview")) }
        }.task {
            do {
                try await queue.verifySourceForUse(job)
                let project = try preset.applying(to: job.snapshot)
                let pictures = Set(project.assets.filter { $0.kind != .audio }.map(\.id))
                guard let first = project.clips.filter({ pictures.contains($0.assetID) })
                    .map(\.timelineStartTicks).min() else {
                    throw ExportPreviewIssue.noPicture
                }
                let prepared = try await MediaPipeline.prepare(project)
                defer { withExtendedLifetime(prepared) {} }
                try Task.checkCancellation()
                let item = prepared.makePlayerItem()
                let generator = AVAssetImageGenerator(asset: item.asset)
                generator.videoComposition = item.videoComposition
                generator.maximumSize = CGSize(width: 640, height: 640)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                let point = CMTime(value: first, timescale: Project.timescale)
                let frame = try await withTaskCancellationHandler(operation: {
                    try await generator.image(at: point)
                }, onCancel: { generator.cancelAllCGImageGeneration() })
                try await queue.verifySourceForUse(job)
                try Task.checkCancellation()
                image = frame.image
            } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        }
    }
}

private enum ExportPreviewIssue: LocalizedError {
    case noPicture
    var errorDescription: String? { "This timeline contains no picture to preview." }
}
