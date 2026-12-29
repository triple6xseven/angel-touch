// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import UIKit
import QuickLook
import EditingCore

struct ExportStudioView: View {
    @ObservedObject var queue: BackgroundMovieQueue
    let isCurrent: (BackgroundExportSnapshot) -> Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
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
    @State private var currentSources: Set<UUID> = []
    @Environment(\.scenePhase) private var scene

    private struct Recheck: Equatable {
        let ids: [UUID]
        let waitingIDs: [UUID]
        let active: Bool
    }

    private var waiting: [ExportJob] { queue.jobs.filter { $0.status.active || $0.status.queued } }
    private var history: [ExportJob] { queue.jobs.filter { !$0.status.active && !$0.status.queued }.reversed() }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if queue.ready {
                        controls
                    } else if queue.needsRecovery {
                        recovery
                    } else if queue.loading || queue.running {
                        HStack {
                            ProgressView("Opening saved exports")
                            if queue.running {
                                Button("Cancel") { queue.cancel() }.frame(minHeight: 44)
                                    .accessibilityIdentifier("export.cancel")
                            }
                        }
                    } else if queue.issue != nil {
                        Button("Try opening exports again") { Task { await queue.loadIfNeeded() } }
                            .frame(minHeight: 44)
                    }
                    if let issue = queue.issue {
                        HStack {
                            Text(issue).font(.footnote)
                            Spacer()
                            if queue.ready {
                                Button("Dismiss") { queue.dismissIssue() }.frame(minHeight: 44)
                            }
                        }
                    }
                    if !waiting.isEmpty {
                        Text("Queue · \(waiting.count)").font(.headline)
                        if !queue.running {
                            Text("Your next background MP4 starts these jobs first. A retry of that exact project version and format counts as the requested export.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(waiting) { job in row(job) }
                    }
                    if !history.isEmpty {
                        Text("History").font(.headline)
                        ForEach(history) { job in row(job) }
                    }
                    if queue.ready && !queue.running { ExportRecoveryList(queue: queue) }
                    Text("Full timelines only. Up to 1080p, six pending jobs, twelve entries and 2 GiB of saved movies. Use regular Export for larger canvases. iOS may stop long exports in the background.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding().frame(maxWidth: 620).frame(maxWidth: .infinity)
            }
            .background(palette.ground.ignoresSafeArea())
            .navigationTitle("Export Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { if await queue.loadIfNeeded() { queue.refresh() } }
            .task(id: Recheck(ids: queue.jobs.map(\.id), waitingIDs: waiting.map(\.id), active: scene == .active)) {
                currentSources = []
                guard scene == .active, queue.ready else { return }
                queue.refresh()
                var matches = Set<UUID>()
                for job in queue.jobs where isCurrent(job.snapshot) {
                    if Task.isCancelled { return }
                    do {
                        try await ExportFileStamp.verifyOffMain(job)
                        if !Task.isCancelled { matches.insert(job.id) }
                    } catch { continue }
                }
                if !Task.isCancelled { currentSources = matches }
            }
            .sheet(item: $request) { choice in
                ExportFormatsView(queue: queue, source: choice.source)
            }
            .sheet(item: $sharing) { receipt in ExportShareSheet(url: receipt.url) }
            .quickLookPreview($previewURL)
            .confirmationDialog("Delete this local MP4 and its history entry?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { id in
                Button("Delete local export", role: .destructive) { queue.removeReceipt(id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Your project, original media and copies saved in Photos stay intact.")
            }
        }.preferredColorScheme(.dark)
    }

    private var recovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Saved queue unavailable", systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text("Keep the existing journal and movies, then start with an empty queue. Saved projects and originals stay unchanged.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Preserve and restart queue") { recover = true }
                .frame(minHeight: 44)
                .accessibilityIdentifier("export.recover")
                .confirmationDialog("Keep a backup and start a new export queue?", isPresented: $recover,
                                    titleVisibility: .visible) {
                    Button("Preserve and restart") { queue.preserveAndRestart() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The previous history and presets will not appear in the new queue. The original journal and movies stay on this device.")
                }
        }
        .padding().background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("Next background export", systemImage: "film.stack").font(.headline)
            Text(queue.nextPresets.map(\.name).joined(separator: "  ·  "))
                .font(.subheadline).foregroundStyle(palette.mint)
            Button {
                request = FormatRequest(source: nil)
            } label: {
                Label("Choose formats", systemImage: "rectangle.3.group")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered).accessibilityIdentifier("export.formats")
            Text("Choose formats here, then select Clean MP4 or Captioned MP4 in background from the editor’s Export menu. Formats reset to Original after each batch.")
                .font(.footnote).foregroundStyle(.secondary)
            if queue.state.freeSlots < queue.nextPresets.count && !queue.running {
                Text("Choose fewer formats or remove an entry to make room for the next export.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if !queue.running && !waiting.isEmpty {
                Text("Available staging slots · \(queue.availableStageSlots). The next export has reserved space in the queue.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if queue.stopping {
                ProgressView("Stopping export")
            } else if (queue.running && !waiting.isEmpty) || queue.state.paused {
                Button { queue.pause(!queue.state.paused) } label: {
                    Label(queue.state.paused ? (queue.running ? "Resume queue" : "Allow the next background export") : "Pause after current job",
                          systemImage: queue.state.paused ? "play.fill" : "pause.fill")
                        .frame(minHeight: 44)
                }.accessibilityIdentifier("export.pause")
            }
            if queue.running, !queue.stopping, waiting.contains(where: { $0.status.queued }) {
                Button("Stop batch", role: .destructive) { confirmStop = true }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("export.stop.batch")
                    .confirmationDialog("Stop this batch?", isPresented: $confirmStop, titleVisibility: .visible) {
                        Button("Stop batch", role: .destructive) {
                            queue.cancel(reason: "Batch stopped. Queue a retry for the movies you still want.")
                        }
                        Button("Keep batch", role: .cancel) {}
                    } message: {
                        Text("The active export will be cancelled and waiting jobs will become interrupted. Completed movies and originals are safe.")
                    }
            }
        }.padding().background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ job: ExportJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(job.title).font(.headline).lineLimit(2)
                Spacer(minLength: 4)
                Text(job.status.rawValue.capitalized).font(.caption.bold())
                    .foregroundStyle(job.status == .completed ? palette.mint : palette.lavender)
            }
            Text((job.completed ?? job.created).formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
            Text(job.preset.name + " · " + (job.snapshot.captionStyle == nil ? "Clean MP4" : "Captioned MP4"))
                .font(.subheadline.weight(.medium))
            Text(isCurrent(job.snapshot) && currentSources.contains(job.id) ? "Current source snapshot" : "Saved source snapshot")
                .font(.caption).foregroundStyle(.secondary)
            if let message = job.message { Text(message).font(.footnote) }
            if job.status.active {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(stage(job.status)).font(.footnote)
                    Spacer()
                    Button("Cancel") { queue.cancel() }.frame(minHeight: 44)
                        .accessibilityIdentifier("export.cancel")
                }
            } else if let file = job.result {
                result(job, file)
            } else {
                HStack {
                    if job.status.retryable {
                        Button("Queue retry") { _ = queue.retry(job.id) }
                            .frame(minHeight: 44).disabled(queue.stopping)
                            .accessibilityIdentifier("export.retry")
                    }
                    Spacer()
                    Button("Remove", role: .destructive) { queue.remove(job.id) }.frame(minHeight: 44)
                }
            }
            Button {
                request = FormatRequest(source: job)
            } label: {
                Label("More formats from this snapshot", systemImage: "plus.square.on.square")
                    .font(.subheadline).frame(minHeight: 44)
            }.disabled(queue.stopping).accessibilityIdentifier("export.variants")
        }.padding(14).background(palette.raised, in: RoundedRectangle(cornerRadius: 14))
    }

    private func stage(_ status: ExportJob.Status) -> String {
        switch status {
        case .preparing: "1 of 3 · Preparing timeline"
        case .rendering: "2 of 3 · Encoding MP4"
        default: "3 of 3 · Checking file"
        }
    }

    private func result(_ job: ExportJob, _ file: ExportFileInfo) -> some View {
        let bytes = ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file)
        let duration = file.seconds.formatted(.number.precision(.fractionLength(2)))
        return VStack(alignment: .leading, spacing: 6) {
            Text("\(file.width)×\(file.height) · \(duration) s · \(bytes) · \(file.codec)")
                .font(.footnote.monospacedDigit())
            Text(file.hasAudio ? "Audio track present" : "No audio track")
                .font(.caption).foregroundStyle(.secondary)
            Button {
                previewURL = queue.verifiedReceipt(job.id)?.url
            } label: {
                Label("Play exported movie", systemImage: "play.rectangle")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered).accessibilityIdentifier("export.preview")
            HStack(spacing: 12) {
                Button { sharing = queue.verifiedReceipt(job.id) } label: {
                    Label("Share", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                }
                Button { Task { await queue.saveToPhotos(job.id) } } label: {
                    if queue.saving == job.id { ProgressView() }
                    else { Text(queue.saved == job.id ? "Saved to Photos" : "Save to Photos") }
                }.frame(minHeight: 44).disabled(queue.saving != nil || queue.saved == job.id)
                Spacer(minLength: 0)
                Button(role: .destructive) { deleting = job.id } label: {
                    Image(systemName: "trash").frame(width: 44, height: 44)
                }.accessibilityLabel("Delete local export").disabled(queue.saving == job.id)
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
                Text("Some preserved movies could not be checked. Try again after unlocking your device.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Check preserved movies again") { Task { await scan() } }.frame(minHeight: 44)
            }
            if !films.isEmpty {
                Text("Preserved movies").font(.headline)
                Text("These verified files were saved outside the current history. You can play them, save a copy or free space.")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(films) { movie in
                    VStack(alignment: .leading) {
                        Text(movie.completed.formatted(date: .abbreviated, time: .shortened))
                            .font(.subheadline.weight(.medium))
                        let size = ByteCountFormatter.string(fromByteCount: movie.result.bytes, countStyle: .file)
                        Text("\(movie.result.width)×\(movie.result.height) · \(size) · \(movie.result.codec)")
                            .font(.caption.monospacedDigit())
                        HStack(spacing: 18) {
                            Button("Play") { preview = queue.verifiedRecovery(movie) }.frame(minHeight: 44)
                            Button("Share") {
                                if queue.verifiedRecovery(movie) != nil { sharing = movie }
                            }.frame(minHeight: 44)
                            Spacer()
                            Button(role: .destructive) { deleting = movie } label: {
                                Image(systemName: "trash").frame(width: 44, height: 44)
                            }.accessibilityLabel("Delete preserved movie")
                        }
                    }
                    Divider()
                }
            }
        }
        .task(id: scene) { if scene == .active { await scan() } }
        .quickLookPreview($preview)
        .sheet(item: $sharing) { movie in ExportShareSheet(url: movie.url) }
        .confirmationDialog("Delete this preserved MP4 from the device?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { movie in
            Button("Delete preserved movie", role: .destructive) {
                if queue.removeRecovery(movie) { films.removeAll { $0.id == movie.id } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Save a copy first if you need it. This action cannot be undone.")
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
                        HStack {
                            Button {
                                if !selected.insert(preset).inserted { selected.remove(preset) }
                            } label: {
                                Label(preset.name, systemImage: selected.contains(preset) ? "checkmark.circle.fill" : "circle")
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            }
                            .accessibilityAddTraits(selected.contains(preset) ? .isSelected : [])
                            Text(size(preset)).font(.caption.monospacedDigit())
                            if source != nil && !queue.running {
                                Button { preview = preset } label: {
                                    Image(systemName: "eye").frame(width: 44, height: 44)
                                }.accessibilityLabel("Preview \(preset.name)")
                            }
                            if queue.state.presets.contains(preset) {
                                Button(role: .destructive) {
                                    queue.forget(preset)
                                    selected.remove(preset)
                                } label: { Image(systemName: "trash").frame(width: 44, height: 44) }
                                    .accessibilityLabel("Remove preset \(preset.name)")
                            }
                        }.buttonStyle(.borderless)
                    }
                } header: {
                    Text(source.map { "Captured · " + $0.title } ?? "Next background MP4")
                } footer: {
                    Text("Each output rebuilds the timeline at the selected size. Pictures and crops fit with borders. Webcam stacks fill each frame. Check framing in the editor before capture. The existing MP4 encoder controls quality.")
                }
                if let preview, let source, !queue.running {
                    Section("First picture · without caption overlay") {
                        ExportFirstFrame(job: source, preset: preview).id(preview)
                    }
                }
                Section("Save a size") {
                    TextField("Preset name", text: $name)
                    HStack {
                        TextField("Width", text: $width).keyboardType(.numberPad).accessibilityLabel("Width in pixels")
                        Text("×")
                        TextField("Height", text: $height).keyboardType(.numberPad).accessibilityLabel("Height in pixels")
                    }
                    Button("Save preset") {
                        if queue.savePreset(name, width: Int(width) ?? 0, height: Int(height) ?? 0) { name = "" }
                    }.frame(minHeight: 44)
                }
                if let issue = queue.issue { Text(issue).font(.footnote) }
                if batch.count > slots || slots == 0 {
                    Text("Available slots · \(slots). Choose fewer formats or remove an entry first.")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if source != nil && !queue.running {
                    Text("Staged variants will run first when you start your next background MP4 from the editor.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Export formats").navigationBarTitleDisplayMode(.inline)
            .onAppear { selected = source == nil ? Set(queue.nextPresets) : [] }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(source == nil ? "Use \(batch.count)" : "Queue \(batch.count)") {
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
        return "Canvas"
    }
}

private struct ExportFirstFrame: View {
    let job: ExportJob
    let preset: ExportPreset
    @State private var image: CGImage?
    @State private var errorText: String?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: 260)
            } else if let errorText { Text(errorText) }
            else { ProgressView() }
        }.task {
            do {
                try await ExportFileStamp.verifyOffMain(job)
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
                try await ExportFileStamp.verifyOffMain(job)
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
