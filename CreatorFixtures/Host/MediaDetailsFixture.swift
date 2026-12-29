// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import EditingCore

@MainActor
struct MediaDetailsFixture: View {
    @State private var job: String?
    @State private var player = AVPlayer()
    @State private var project: Project?
    @State private var baseline: Data?
    @State private var message: String?
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 16) {
            if let project, let clip = project.clips.first, let asset = project.assets.first {
                TimelineWorkspace(project: project, selectedID: clip.id, player: player, seekPending: false,
                                  choose: { _ in }, seek: { _ in }, compact: true)
                Button("Check original and discard generated source") { discard(asset) }
                    .accessibilityIdentifier("details.discard")
            } else {
                ForEach(["smoke", "wav", "jpg", "png", "mp4"], id: \.self) { ext in
                    Button("Check " + ext) { message = nil; errorText = nil; job = ext }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("details." + ext)
                }
                if let message { Text(verbatim: message).accessibilityIdentifier("details.receipt") }
                if job != nil { ProgressView() }
            }
            if let errorText { Text(verbatim: errorText).accessibilityIdentifier("details.failure") }
        }
        .padding()
        .disabled(job != nil)
        .task(id: job) {
            guard let job else { return }
            defer { self.job = nil }
            do {
                if job == "smoke" {
                    message = try await MediaDetailsProof.run()
                } else {
                    let source = try await MediaDetailsProof.stage(job)
                    do {
                        try Task.checkCancellation()
                        let original = try MediaPipeline.mediaURL(for: source)
                        baseline = try Data(contentsOf: original)
                        let clip = Clip(assetID: source.id, sourceDurationTicks: source.durationTicks)
                        project = Project(assets: [source], clips: [clip])
                    } catch {
                        try? MediaPipeline.discardUncommittedImport(source)
                        throw error
                    }
                }
            } catch {
                errorText = "\(error.localizedDescription) [\(String(reflecting: error))]"
            }
        }
    }

    private func discard(_ asset: MediaAsset) {
        do {
            let url = try MediaPipeline.mediaURL(for: asset)
            guard let baseline, try Data(contentsOf: url) == baseline else {
                throw MediaDetailsProof.Failure("original changed")
            }
            try MediaPipeline.discardUncommittedImport(asset)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw MediaDetailsProof.Failure("cleanup failed")
            }
            project = nil
            self.baseline = nil
            message = "Synthetic original unchanged"
        } catch { errorText = error.localizedDescription }
    }
}
