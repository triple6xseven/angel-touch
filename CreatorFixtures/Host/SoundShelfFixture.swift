// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import EditingCore

#if DEBUG
/// A separate test bundle. All imports come from generated WAVs and the
/// regular import and history APIs run against an isolated in-memory project.
@MainActor
private final class ShelfProject: ObservableObject {
    @Published var history: ProjectHistory?
    @Published var selectedID: UUID?
    @Published var failure: String?
    @Published var report = "Empty"
    @Published var inserting = false
    private var epoch = UUID()
    private var imports: [MediaAsset] = []
    let store: SoundShelfStore

    init() {
        let suite = ProcessInfo.processInfo.environment["SOUND_FIXTURE_SUITE"].flatMap(UUID.init(uuidString:)) ?? UUID()
        let root = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
            .appendingPathComponent("Sound-Fixture-" + suite.uuidString, isDirectory: true)
        store = SoundShelfStore(root: root)
    }

    func mount() async throws {
        guard history == nil else { return }
        let current = epoch
        let file = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: file) }
        let first = try await MediaPipeline.importFile(file)
        var adopted = false
        defer { if !adopted { try? MediaPipeline.discardUncommittedImport(first) } }
        try Task.checkCancellation()
        guard epoch == current, history == nil else { throw CancellationError() }
        let clip = Clip(assetID: first.id, sourceDurationTicks: 1_200, timelineStartTicks: 300,
                        track: 1, playbackSpeed: .double)
        let timeline = try ProjectHistory(Project(assets: [first], clips: [clip]))
        imports.append(first)
        adopted = true
        history = timeline
        refresh()
    }

    var insertion: SoundShelfInsertion {
        let opened = epoch
        return SoundShelfInsertion { [weak self] url in
            guard let self, self.epoch == opened, self.history != nil else { throw CancellationError() }
            guard !self.inserting else { throw SoundShelf.Issue.busy }
            self.inserting = true
            defer { self.inserting = false }
            try Task.checkCancellation()
            let imported = try await MediaPipeline.importFile(url)
            var retained = false
            defer { if !retained { try? MediaPipeline.discardUncommittedImport(imported) } }
            try Task.checkCancellation()
            guard opened == self.epoch, var history = self.history else { throw CancellationError() }
            guard imported.kind == .audio else { throw SoundShelf.Issue.unsupported }
            let copy = try MediaPipeline.mediaURL(for: imported)
            guard copy != url, try Data(contentsOf: url) == Data(contentsOf: copy) else {
                throw SoundShelf.Issue.corrupt
            }
            let batch = try ImportBatch.append([imported], to: history.current)
            try history.edit { $0 = batch.project }
            self.imports.append(imported)
            retained = true
            self.history = history
            self.refresh()
        }
    }

    func travel(redo: Bool) {
        guard var current = history, !inserting else { return }
        if redo { current.redo() } else { current.undo() }
        history = current
        refresh()
    }

    func refresh() {
        guard let project = history?.current, let clip = project.clips.last else { return }
        selectedID = clip.id
        report = "\(project.clips.count) clips · track \(clip.track) · start \(clip.timelineStartTicks) · duration \(clip.timelineDurationTicks) · \(clip.assetID.uuidString)"
    }

    func cleanup() {
        epoch = UUID()
        history = nil
        selectedID = nil
        for copy in imports {
            do { try MediaPipeline.discardUncommittedImport(copy) }
            catch { failure = "Cleanup failed: \(error.localizedDescription)" }
        }
        imports = []
        report = "Empty"
    }
}

@MainActor
struct SoundShelfFixture: View {
    private enum Job { case mount, shelf, clip, seed, convert, editAudio, tags }
    @StateObject private var model = ShelfProject()
    @State private var job: Job?
    @State private var result: String?
    @State private var shelf = false
    @State private var mix: AudioMixRequest?
    @State private var player = AVPlayer()

    var body: some View {
        VStack(spacing: 18) {
            if let history = model.history, let first = history.current.clips.first,
               let asset = history.current.assets.first {
                TimelineWorkspace(project: history.current, selectedID: model.selectedID, player: player,
                                  seekPending: false, choose: { model.selectedID = $0.id }, seek: { _ in })
                    .frame(maxWidth: 700)
                Text(verbatim: model.report).accessibilityIdentifier("fixture.shelf.report")
                HStack {
                    Button("Mix clip") { mix = AudioMixRequest(clip: first, asset: asset) }
                        .accessibilityIdentifier("fixture.shelf.mix")
                    Button("Undo") { model.travel(redo: false) }
                        .disabled(!history.canUndo).accessibilityIdentifier("fixture.shelf.undo")
                    Button("Redo") { model.travel(redo: true) }
                        .disabled(!history.canRedo).accessibilityIdentifier("fixture.shelf.redo")
                    Button("Discard imports") { model.cleanup() }
                        .accessibilityIdentifier("fixture.shelf.discard")
                }
                .disabled(model.inserting)
            } else {
                Button("Mount project") { begin(.mount) }.accessibilityIdentifier("fixture.shelf.mount")
                Button("Seed diagnostic pulse") { begin(.seed) }.accessibilityIdentifier("fixture.shelf.seed")
                Button("Check file metadata") { begin(.tags) }.accessibilityIdentifier("fixture.shelf.tags")
                Button("Check audio edits") { begin(.editAudio) }.accessibilityIdentifier("fixture.shelf.editAudio")
                Button("Check sound conversions") { begin(.convert) }.accessibilityIdentifier("fixture.shelf.convert")
                Button("Check library storage") { begin(.shelf) }.accessibilityIdentifier("fixture.shelf.smoke")
                Button("Check rendered audio") { begin(.clip) }.accessibilityIdentifier("fixture.shelf.clip")
                if let result { Text(verbatim: result).accessibilityIdentifier("fixture.shelf.checked") }
            }
            Button("Open library") { shelf = true }.accessibilityIdentifier("fixture.shelf.open")
            if job != nil { ProgressView() }
            if let failure = model.failure {
                Text(verbatim: failure).accessibilityIdentifier("fixture.shelf.failure")
            }
        }
        .buttonStyle(.bordered)
        .disabled(job != nil)
        .sheet(isPresented: $shelf) { SoundShelfView() }
        .sheet(item: $mix) { request in
            AudioMixPanel(request: request) { _, _, _ in model.failure = "Unexpected mixer commit" }
        }
        .environment(\.soundShelfStore, model.store)
        .environment(\.soundShelfInsertion, model.history != nil ? model.insertion : nil)
        .task(id: job) {
            guard let job else { return }
            defer { self.job = nil }
            do {
                switch job {
                case .seed:
                    let url = try DemoFixture.makeAudio()
                    defer { DemoFixture.discardAudio(at: url) }
                    let item = try await model.store.add(url, title: "Pulse")
                    result = "Seeded " + item.title
                case .mount: try await model.mount()
                case .tags: result = try await SoundTagProof.run()
                case .editAudio: result = try await SoundEditProof.run()
                case .convert: result = try await DebugSoundConversionSmoke.run()
                case .shelf: result = try await DebugSoundShelfSmoke.run()
                case .clip: result = try await DebugClipAudioSmoke.run()
                }
            } catch {
                model.failure = "\(job): \(error.localizedDescription) [\(String(reflecting: error))]"
            }
        }
    }

    private func begin(_ next: Job) {
        guard job == nil else { return }
        model.failure = nil
        result = nil
        job = next
    }
}
#else
struct SoundShelfFixture: View {
    var body: some View { Text("Use the Debug configuration for sound interactions.") }
}
#endif
