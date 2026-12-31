// SPDX-License-Identifier: MIT
import AVFoundation
import SwiftUI
import EditingCore

/// This fixture only stages a generated diagnostic WAV. The project lives in
/// memory, and only the import returned by this invocation can be discarded.
#if DEBUG
@MainActor
struct AudioFixture: View {
    private enum Job: Equatable { case mount, smoke }

    @Environment(\.scenePhase) private var phase
    @State private var job: Job?
    @State private var project: Project?
    @State private var player = AVPlayer()
    @State private var request: AudioMixRequest?
    @State private var failure: String?
    @State private var smokeResult: String?
    @State private var measurement: String?
    @State private var report = "No commits"
    @State private var commits = 0
    @State private var cleaned = false

    var body: some View {
        VStack(spacing: 12) {
            if let project, let asset = project.assets.first, let clip = project.clips.first {
                Button("Discard diagnostic import") { discard() }
                    .accessibilityIdentifier("fixture.audio.cleanup")
                TimelineWorkspace(project: project, selectedID: clip.id, player: player, seekPending: false,
                                  choose: { _ in report = "Selected audio" },
                                  seek: { report = "Requested \($0)" }, compact: true)
                    .frame(width: 320)
                    .task(id: asset.id) { await observeMountedRead(asset) }
                if let measurement {
                    Text(verbatim: measurement).accessibilityIdentifier("fixture.audio.waveform")
                } else if failure == nil {
                    ProgressView("Waiting for the timeline to read PCM")
                }
                HStack {
                    Button("Mix") { request = AudioMixRequest(clip: clip, asset: asset) }
                        .accessibilityIdentifier("fixture.audio.mix")
                    Button("Inherited mix") { openInherited(clip, asset: asset) }
                        .accessibilityIdentifier("fixture.audio.inherited")
                }
                .buttonStyle(.bordered)
                .disabled(measurement == nil)
                Text(verbatim: report).accessibilityIdentifier("fixture.audio.report")
            } else {
                Button("Mount synthetic audio") { begin(.mount) }
                    .disabled(job != nil).accessibilityIdentifier("fixture.audio.mount")
                Button("Run PCM smoke") { begin(.smoke) }
                    .disabled(job != nil).accessibilityIdentifier("fixture.audio.smoke")
                if job != nil { ProgressView() }
                if let smokeResult {
                    Text(verbatim: smokeResult).accessibilityIdentifier("fixture.audio.smokeResult")
                }
                if cleaned {
                    Text("Removed diagnostic import").accessibilityIdentifier("fixture.audio.cleaned")
                }
            }
            if let failure {
                Text(verbatim: failure).font(.caption).accessibilityIdentifier("fixture.audio.failure")
            }
        }
        .sheet(item: $request) { opened in
            AudioMixPanel(request: opened) { gain, fadeIn, fadeOut in
                do {
                    var updated = Project(assets: [opened.asset], clips: [opened.clip])
                    try updated.setAudioEnvelope(clipID: opened.id, gainPercent: gain,
                                                 fadeInTicks: fadeIn, fadeOutTicks: fadeOut)
                    project = updated
                    commits += 1
                    report = "Commit \(commits) · \(gain), \(fadeIn), \(fadeOut)"
                } catch { failure = "Commit failed. \(error.localizedDescription)" }
            }
        }
        .task(id: job) {
            guard let job else { return }
            defer { self.job = nil }
            do {
                switch job {
                case .mount: try await mount()
                case .smoke: smokeResult = try await DebugWaveformSmoke.run()
                }
            } catch {
                failure = "\(job) failed. \(error.localizedDescription) [\(String(reflecting: error))]"
            }
        }
        .onChange(of: phase) { _, value in
            if value == .background { job = nil; discard() }
        }
        .onDisappear { if request == nil { discard() } }
    }

    private func begin(_ next: Job) {
        guard job == nil, project == nil else { return }
        failure = nil
        smokeResult = nil
        cleaned = false
        commits = 0
        report = "No commits"
        job = next
    }

    private func mount() async throws {
        let generated = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: generated) }
        let asset = try await MediaPipeline.importFile(generated)
        do {
            try Task.checkCancellation()
            let clip = Clip(assetID: asset.id, sourceDurationTicks: 600)
            let current = Project(assets: [asset], clips: [clip])
            try current.validate()
            project = current
        } catch {
            try MediaPipeline.discardUncommittedImport(asset)
            throw error
        }
    }

    private func discard() {
        guard let asset = project?.assets.first else { return }
        do {
            let url = try MediaPipeline.mediaURL(for: asset)
            try MediaPipeline.discardUncommittedImport(asset)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                failure = "The generated import still exists."
                return
            }
            request = nil
            project = nil
            measurement = nil
            cleaned = true
        } catch { failure = "Import cleanup failed. \(error.localizedDescription)" }
    }

    private func openInherited(_ clip: Clip, asset: MediaAsset) {
        var trimmed = clip
        trimmed.sourceStartTicks = 300
        trimmed.audioEnvelope = ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 1200,
                                                  gainPercent: 80, fadeInTicks: 450, fadeOutTicks: 450)
        request = AudioMixRequest(clip: trimmed, asset: asset)
    }

    /// The compact 320 pt workspace leaves 276 pt for the entire 600-tick clip.
    /// Its single tile has 4 ticks per bin. This lookup cannot decode the WAV
    /// itself. The mixer stays closed until the timeline populated the cache.
    private func observeMountedRead(_ asset: MediaAsset) async {
        guard measurement == nil else { return }
        let cache = AudioWaveformCache.shared
        guard let source = await cache.source(for: asset),
              let tile = WaveformEnvelope.Tile(source: 0..<600, binTicks: 4) else {
            if !Task.isCancelled { failure = "Cannot resolve the staged diagnostic WAV." }
            return
        }
        for _ in 0..<150 {
            guard !Task.isCancelled, project?.assets.first?.id == asset.id else { return }
            if let result = await cache.cachedMeasurement(for: source, tile: tile) {
                guard !Task.isCancelled else { return }
                guard result.levels.count == 150, result.levels[0]?.peak == 0,
                      let pulse = result.levels[37], abs(pulse.peak - 0.82) < 0.002,
                      pulse.rms > 0.5, result.levels[149]?.peak == 0 else {
                    failure = "Timeline tile is missing the pulse or measured silence."
                    return
                }
                measurement = "Timeline read \(result.levels.count) bins · pulse and silence"
                return
            }
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        }
        failure = "No waveform from the mounted timeline after 15 seconds."
    }
}
#else
struct AudioFixture: View {
    var body: some View { Text("Audio interactions require the Debug configuration.") }
}
#endif
