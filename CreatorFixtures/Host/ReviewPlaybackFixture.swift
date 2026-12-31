// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

#if DEBUG
@preconcurrency import AVFoundation
import UIKit

/// An in-memory project with the shipping timeline and a single native player.
/// The test readouts are observations. They never dispatch keyboard commands.
@MainActor
struct ReviewPlaybackFixture: View {
    @StateObject private var probe = ReviewPlaybackProbe()
    @State private var session = TimelineEditSession()
    @State private var note = ""
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(verbatim: probe.observation)
                    .accessibilityIdentifier("review.playback.clock")
                Text(verbatim: "Seeks \(probe.completedSeeks)")
                    .accessibilityIdentifier("review.playback.seeks")
                Text(verbatim: "Markers \(session.markers.count) at \(session.markers.last?.tick ?? -1)")
                    .accessibilityIdentifier("review.playback.markers")
                Spacer()
                if probe.project != nil {
                    Button("Discard generated media") { probe.discard() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("review.playback.cleanup")
                }
            }
            .font(.callout.monospacedDigit())
            Text(verbatim: probe.diagnostics)
                .font(.caption.monospacedDigit())
                .accessibilityIdentifier("review.playback.details")
            if let failure = probe.failure {
                Text(verbatim: failure).foregroundStyle(.orange)
                    .accessibilityIdentifier("review.playback.failure")
            }
            if probe.cleaned {
                Text("Generated import removed").accessibilityIdentifier("review.playback.cleaned")
            } else {
                // A passive AVPlayerLayer keeps the transport under the
                // timeline's control. There is no second keyboard responder.
                ReviewPlaybackSurface(probe: probe)
                    .frame(width: 288, height: 162)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                if let project = probe.project {
                    TimelineWorkspace(project: project, selectedID: probe.selection,
                                      player: probe.player, seekPending: probe.pending,
                                      choose: probe.choose, seek: probe.seek, compact: true,
                                      hostSession: $session, keyboard: probe.keys)
                    TextField("Review notes", text: $note)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("review.playback.note")
                }
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task { await probe.run() }
        .onChange(of: phase) { _, value in if value == .background { probe.discard() } }
        .onDisappear { probe.discard() }
    }
}

@MainActor
private struct ReviewPlaybackSurface: UIViewRepresentable {
    let probe: ReviewPlaybackProbe

    final class Screen: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }

    func makeUIView(context: Context) -> Screen {
        let view = Screen()
        let picture = view.layer as? AVPlayerLayer
        picture?.player = probe.player
        probe.picture = picture
        return view
    }

    func updateUIView(_ uiView: Screen, context: Context) {}

    static func dismantleUIView(_ uiView: Screen, coordinator: ()) {
        (uiView.layer as? AVPlayerLayer)?.player = nil
    }
}

@MainActor
private final class ReviewPlaybackProbe: ObservableObject {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    let player = AVPlayer()
    let keys = TimelineKeyPreferences(directory: nil)
    weak var picture: AVPlayerLayer?

    @Published private(set) var project: Project?
    @Published private(set) var selection: UUID?
    @Published private(set) var pending = false
    @Published private(set) var completedSeeks = 0
    @Published private(set) var observation = "Preparing"
    @Published private(set) var failure: String?
    @Published private(set) var cleaned = false

    private let clock = ContinuousClock()
    private var prepared: PreparedMedia?
    private var imported: MediaAsset?
    private var stopped = false
    private var seekID: UUID?
    private var target = CMTime.invalid
    private var deadline: ContinuousClock.Instant?
    private var completed = false
    private var stable: (time: CMTime, since: ContinuousClock.Instant)?
    private var playingFrom: Int64?

    func run() async {
        guard !stopped, imported == nil else { return }
        do {
            try await prepare()
            while !stopped {
                try Task.checkCancellation()
                try observe()
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if !Task.isCancelled, !stopped {
                failure = "\(error.localizedDescription) \(diagnostics)"
            }
            discard()
        }
    }

    private func prepare() async throws {
        let movie = try await DemoFixture.make()
        defer { try? FileManager.default.removeItem(at: movie) }
        try checkActive()
        let source = try await MediaPipeline.importFile(movie)
        imported = source
        try checkActive()
        guard source.kind == .video, source.durationTicks >= 3_600 else {
            throw Failure(message: "The generated recording is shorter than six seconds.")
        }
        // Reuse a single six-second import. At 15 seconds there is room
        // for pointer momentum in either direction and visible playback.
        let clips = (0..<5).map { index in
            let start: Int64 = index == 1 ? 600 : 0
            return Clip(assetID: source.id, sourceStartTicks: start, sourceDurationTicks: 3_600 - start,
                        timelineStartTicks: Int64(index) * 3_600)
        }
        let edit = Project(assets: [source], clips: clips, canvasWidth: 640, canvasHeight: 360)
        let media = try await MediaPipeline.prepare(edit)
        try checkActive()
        prepared = media
        let item = media.makePlayerItem()
        player.replaceCurrentItem(with: item)
        let until = clock.now.advanced(by: .seconds(20))
        while item.status == .unknown, clock.now < until {
            try checkActive()
            try await Task.sleep(for: .milliseconds(50))
        }
        try checkActive()
        guard item.status == .readyToPlay, player.currentItem === item else {
            if let error = item.error { throw error }
            throw Failure(message: "The prepared item never became ready.")
        }
        selection = clips[2].id
        project = edit
        seek(9_000)
    }

    private func checkActive() throws {
        try Task.checkCancellation()
        if stopped { throw CancellationError() }
    }

    func choose(_ clip: Clip) {
        guard !pending, project?.clips.contains(clip) == true else { return }
        player.pause()
        selection = clip.id
        seek(clip.timelineStartTicks)
    }

    func seek(_ tick: Int64) {
        guard !stopped, !pending, project != nil else { return }
        let id = UUID()
        seekID = id
        pending = true
        completed = false
        stable = nil
        playingFrom = nil
        target = CMTime(value: tick, timescale: Project.timescale)
        deadline = clock.now.advanced(by: .seconds(12))
        observation = "Seeking"
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekID == id, !self.stopped else { return }
                guard finished else {
                    self.failure = "AVPlayer interrupted a seek. \(self.diagnostics)"
                    self.discard()
                    return
                }
                self.completed = true
            }
        }
    }

    private func observe() throws {
        guard let item = player.currentItem, item.status == .readyToPlay, player.status != .failed else {
            if let error = player.currentItem?.error ?? player.error { throw error }
            throw Failure(message: "Playback lost its ready item.")
        }
        let time = player.currentTime()
        let scaled = CMTimeConvertScale(time, timescale: Project.timescale, method: .roundTowardZero)
        let paused = player.rate == 0 && player.timeControlStatus == .paused
        if pending {
            if let deadline, clock.now >= deadline {
                throw Failure(message: "Seek did not settle on the requested composition tick.")
            }
            guard completed, paused, picture?.isReadyForDisplay == true,
                  time.isNumeric, CMTimeCompare(time, target) == 0 else { return }
            seekID = nil
            pending = false
            completedSeeks += 1
        }
        guard scaled.isNumeric else { throw Failure(message: "AVPlayer returned a non-numeric clock.") }

        // Do not advertise a single intermediate callback during a wheel
        // gesture. Read the actual paused clock again after input settles.
        if paused {
            playingFrom = nil
            if let stable, CMTimeCompare(stable.time, time) == 0 {
                if stable.since.duration(to: clock.now) >= .milliseconds(250) {
                    publish("Paused \(scaled.value)")
                }
            } else {
                stable = (time, clock.now)
                publish("Settling")
            }
        } else {
            stable = nil
            if player.timeControlStatus == .playing, player.rate > 0 {
                if let playingFrom {
                    if scaled.value >= playingFrom + TimelineNavigationPlan.stepTicks,
                       !observation.hasPrefix("Playing ") {
                        publish("Playing \(scaled.value)")
                    }
                } else {
                    playingFrom = scaled.value
                    publish("Starting")
                }
            } else {
                playingFrom = nil
                publish("Waiting")
            }
        }
    }

    private func publish(_ value: String) {
        if observation != value { observation = value }
    }

    var diagnostics: String {
        let actual = player.currentTime()
        return "Clock \(actual.value)/\(actual.timescale), target \(target.value)/\(target.timescale), " +
            "rate \(player.rate), control \(player.timeControlStatus.rawValue), callback \(completed), " +
            "picture \(picture?.isReadyForDisplay == true), completed seeks \(completedSeeks)."
    }

    func discard() {
        stopped = true
        seekID = nil
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        picture?.player = nil
        prepared = nil
        project = nil
        guard let source = imported else { return }
        do {
            let url = try MediaPipeline.mediaURL(for: source)
            try MediaPipeline.discardUncommittedImport(source)
            guard !FileManager.default.fileExists(atPath: url.path) else {
                throw Failure(message: "The generated import still exists.")
            }
            imported = nil
            cleaned = true
        } catch {
            failure = "\(failure ?? "") Cleanup failed. \(error.localizedDescription)"
        }
    }
}
#else
struct ReviewPlaybackFixture: View {
    var body: some View { Text("Review playback requires the Debug configuration.") }
}
#endif
