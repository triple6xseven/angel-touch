// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import EditingCore

#if DEBUG
@MainActor
struct AudioFileFixture: View {
    private enum Job { case mount, smoke }
    @State private var job: Job?
    @State private var edit: Project?
    @State private var player = AVPlayer()
    @State private var request: AudioMixRequest?
    @State private var failure: String?
    @State private var receipt: String?
    @State private var cleaned = false
    @State private var commits = 0

    var body: some View {
        VStack(spacing: 16) {
            if let edit, let asset = edit.assets.first, let clip = edit.clips.first {
                TimelineWorkspace(project: edit, selectedID: clip.id, player: player, seekPending: false,
                                  choose: { _ in }, seek: { _ in }, compact: true)
                Button("Audio mix") { request = AudioMixRequest(clip: clip, asset: asset) }
                    .accessibilityIdentifier("file.mix")
                Text(verbatim: "Commits \(commits)").accessibilityIdentifier("file.edits")
                Button("Discard generated source") { discard() }.accessibilityIdentifier("file.discard")
            } else {
                Button("Stage test movie") { job = .mount }.accessibilityIdentifier("file.mount")
                Button("Run audio file smoke") { job = .smoke }.accessibilityIdentifier("file.smoke")
                if job != nil { ProgressView() }
                if let receipt { Text(verbatim: receipt).accessibilityIdentifier("file.receipt") }
                if cleaned { Text("Generated movie removed").accessibilityIdentifier("file.cleaned") }
            }
            if let failure { Text(verbatim: failure).accessibilityIdentifier("file.failure") }
        }
        .padding()
        .disabled(job != nil)
        .sheet(item: $request) { opened in
            AudioMixPanel(request: opened) { _, _, _ in commits += 1 }
        }
        .task(id: job) {
            guard let job else { return }
            defer { self.job = nil }
            do {
                switch job {
                case .smoke:
                    receipt = try await DebugAudioFileSmoke.run()
                case .mount:
                    let movie = try await DebugAudioFileSmoke.makeMovie()
                    defer { try? FileManager.default.removeItem(at: movie) }
                    try Task.checkCancellation()
                    let original = try await MediaPipeline.importFile(movie)
                    guard !Task.isCancelled else {
                        try MediaPipeline.discardUncommittedImport(original)
                        return
                    }
                    // Make a half-second selection. Extraction must still
                    // read the original two-second track, including its tail.
                    let clip = Clip(assetID: original.id, sourceStartTicks: 300, sourceDurationTicks: 300)
                    edit = Project(assets: [original], clips: [clip])
                }
            } catch {
                failure = "\(error.localizedDescription) [\(String(reflecting: error))]"
            }
        }
    }

    private func discard() {
        guard let source = edit?.assets.first else { return }
        do {
            let url = try MediaPipeline.mediaURL(for: source)
            try MediaPipeline.discardUncommittedImport(source)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                failure = "Generated source remains after cleanup"
                return
            }
            edit = nil
            cleaned = true
        } catch { failure = "Cleanup failed. \(error.localizedDescription)" }
    }
}
#else
struct AudioFileFixture: View {
    var body: some View { Text("Debug fixture only") }
}
#endif
