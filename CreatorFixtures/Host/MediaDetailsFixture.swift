// SPDX-License-Identifier: MIT
import SwiftUI
import AVFoundation
import EditingCore

@MainActor
struct MediaDetailsFixture: View {
    @State private var job: String?
    @State private var player = AVPlayer()
    @State private var project: Project?
    @State private var selectedID: UUID?
    @State private var baselines: [UUID: Data] = [:]
    @State private var message: String?
    @State private var errorText: String?

    var body: some View {
        VStack(spacing: 16) {
            if let project {
                if project.assets.count == 2,
                   let clip = project.clips.first(where: { $0.id == selectedID }),
                   let active = project.assets.first(where: { $0.id == clip.assetID }) {
                    Text(verbatim: active.filename).accessibilityIdentifier("details.primary")
                }
                TimelineWorkspace(project: project, selectedID: selectedID, player: player, seekPending: false,
                                  choose: { selectedID = $0.id }, seek: { _ in }, compact: true)
                Button("Check originals and discard generated sources") { discard(project.assets) }
                    .accessibilityIdentifier("details.discard")
            } else {
                ForEach(["smoke", "wav", "jpg", "png", "mp4", "pair"], id: \.self) { ext in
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
                    try await prepare(job)
                }
            } catch {
                errorText = "\(error.localizedDescription) [\(String(reflecting: error))]"
            }
        }
    }

    private func prepare(_ kind: String) async throws {
        var assets: [MediaAsset] = []
        var clips: [Clip] = []
        var originals: [UUID: Data] = [:]
        do {
            // The initially active photo and the one-frame audio region have
            // different filenames, metadata formats and available commands.
            let extensions = kind == "pair" ? ["jpg", "wav"] : [kind]
            for ext in extensions {
                let source = try await MediaDetailsProof.stage(ext)
                assets.append(source)
                try Task.checkCancellation()
                let url = try MediaPipeline.mediaURL(for: source)
                originals[source.id] = try Data(contentsOf: url)
                let length: Int64 = kind == "pair" ? (clips.isEmpty ? 600 : 20) : source.durationTicks
                clips.append(Clip(assetID: source.id, sourceDurationTicks: length,
                                  timelineStartTicks: clips.isEmpty ? 0 : 900))
            }
            let edit = Project(assets: assets, clips: clips)
            try edit.validate()
            baselines = originals
            selectedID = clips.first?.id
            project = edit
        } catch {
            for asset in assets { try? MediaPipeline.discardUncommittedImport(asset) }
            throw error
        }
    }

    private func discard(_ assets: [MediaAsset]) {
        do {
            for asset in assets {
                let url = try MediaPipeline.mediaURL(for: asset)
                guard let baseline = baselines[asset.id], try Data(contentsOf: url) == baseline else {
                    throw MediaDetailsProof.Failure("original changed")
                }
            }
            for asset in assets {
                let url = try MediaPipeline.mediaURL(for: asset)
                try MediaPipeline.discardUncommittedImport(asset)
                guard !FileManager.default.fileExists(atPath: url.path) else {
                    throw MediaDetailsProof.Failure("cleanup failed")
                }
            }
            project = nil
            selectedID = nil
            baselines = [:]
            message = assets.count == 2 ? "Both originals unchanged" : "Synthetic original unchanged"
        } catch { errorText = error.localizedDescription }
    }
}
