import AVFoundation
import SwiftUI
import EditingCore

// An isolated app built only by creator-fixture.yml. No access to editor storage.
@main
struct CreatorHarness: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--library") {
                SoundShelfFixture().preferredColorScheme(.dark)
            } else if ProcessInfo.processInfo.arguments.contains("--soundfile") {
                AudioFileFixture().preferredColorScheme(.dark)
            } else if ProcessInfo.processInfo.arguments.contains("--review-playback") {
                ReviewPlaybackFixture().preferredColorScheme(.dark)
            } else if ProcessInfo.processInfo.arguments.contains("--audio") {
                AudioFixture().preferredColorScheme(.dark)
            } else if ProcessInfo.processInfo.arguments.contains("--jog") {
                JogInteractionFixture()
            } else if ProcessInfo.processInfo.arguments.contains("--batch") {
                TimelineBatchFixture()
            } else {
                FixtureTimeline().preferredColorScheme(.dark)
            }
        }
    }
}

/// Send real pointer input to the production dial over a scroll view. A fixed
/// midpoint makes both scroll directions observable without decoding a movie.
private struct JogInteractionFixture: View {
    @State private var response = "Idle"

    var body: some View {
        VStack {
            Text(verbatim: response).accessibilityIdentifier("jog.response")
            Button("Reset result") { response = "Idle" }
                .accessibilityIdentifier("jog.clear")
            ScrollView {
                TimelineJogStrip(playhead: { 3_000 }, duration: 6_000, seekPending: false,
                                 seek: { response = "Requested \($0)" },
                                 zoom: { response = $0 ? "Zoom in" : "Zoom out" })
                    .padding()
                Color.clear.frame(height: 1_500)
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct FixtureTimeline: View {
    // Give each interaction test an independent preferences file while keeping its relaunch persistent.
    @StateObject private var keys: TimelineKeyPreferences
    init() {
        let suite = ProcessInfo.processInfo.environment["CREATOR_FIXTURE_KEY_SUITE"].flatMap(UUID.init(uuidString:))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("creator-keys", isDirectory: true)
            .appendingPathComponent(suite?.uuidString ?? "interactive", isDirectory: true)
        _keys = StateObject(wrappedValue: Self.testPreferences(directory))
    }

    private static func testPreferences(_ directory: URL) -> TimelineKeyPreferences {
        if ProcessInfo.processInfo.arguments.contains("--damaged-keys") {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let file = directory.appendingPathComponent("TimelineKeys-v1.json")
                try Data(#"{"version":99,"keys":{}}"#.utf8).write(to: file, options: .withoutOverwriting)
            } catch {
                assertionFailure("Could not seed keyboard settings")
            }
        }
        let keys = TimelineKeyPreferences(directory: directory)
        if ProcessInfo.processInfo.arguments.contains("--seed-profile"), keys.profiles.profiles.isEmpty {
            var alternative = TimelineKeyboard()
            do {
                try alternative.set(nil, for: .find)
                try keys.add(TimelineShortcutProfiles.Profile(name: "Offline", layout: alternative))
            } catch {
                assertionFailure("Could not seed keyboard profile: \(error)")
            }
        }
        return keys
    }
    @State private var player = AVPlayer()
    @State private var selection: UUID?
    @State private var report = "Mounted"
    @State private var pending = ProcessInfo.processInfo.arguments.contains("--pending")
    private static let project: Project = {
        if ProcessInfo.processInfo.arguments.contains("--dense") {
            let video = MediaAsset(filename: "Small.mov", kind: .video, durationTicks: 20)
            let clips = (0..<8_192).map { offset in
                Clip(assetID: video.id, sourceDurationTicks: 20, timelineStartTicks: Int64(offset) * 20)
            }
            return Project(assets: [video], clips: clips)
        }
        let asset = MediaAsset(filename: "Fixture.mov", kind: .video, durationTicks: 6_000)
        return Project(assets: [asset], clips: [
            Clip(assetID: asset.id, sourceDurationTicks: 600),
            Clip(assetID: asset.id, sourceDurationTicks: 20, timelineStartTicks: 900),
            Clip(assetID: asset.id, sourceDurationTicks: 3_000, timelineStartTicks: 3_000)
        ])
    }()

    var body: some View {
        VStack {
            HStack {
                Text(report)
                Button("Pending") { pending.toggle() }
            }
            ScrollView {
                TimelineWorkspace(project: Self.project, selectedID: selection ?? Self.project.clips.first?.id,
                                  player: player, seekPending: pending, choose: {
                    selection = $0.id
                    report = "Selected \($0.timelineStartTicks)"
                }, seek: { report = "Requested \($0)" }, compact: true, keyboard: keys)
            }
        }
    }
}
