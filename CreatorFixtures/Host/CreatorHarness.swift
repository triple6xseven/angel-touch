import AVFoundation
import SwiftUI
import EditingCore

// An isolated app built only by creator-fixture.yml. No access to editor storage.
@main
struct CreatorHarness: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--media-details") {
                MediaDetailsFixture().preferredColorScheme(.dark)
            } else if ProcessInfo.processInfo.arguments.contains("--library") {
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
    private static let desk = ProcessInfo.processInfo.arguments.contains("--workspace")
    @State private var history: ProjectHistory?
    private var snapshot: Project { history?.current ?? Self.project }
    @State private var testWidth: CGFloat = .infinity
    @State private var largeType = false
    private static let project: Project = {
        if ProcessInfo.processInfo.arguments.contains("--dense") {
            let video = MediaAsset(filename: "Small.mov", kind: .video, durationTicks: 20)
            let clips = (0..<8_192).map { offset in
                Clip(assetID: video.id, sourceDurationTicks: 20, timelineStartTicks: Int64(offset) * 20)
            }
            return Project(assets: [video], clips: clips)
        }
        let asset = MediaAsset(filename: "Fixture.mov", kind: .video, durationTicks: 6_000)
        var clips = [
            Clip(assetID: asset.id, sourceDurationTicks: 600),
            Clip(assetID: asset.id, sourceDurationTicks: 20, timelineStartTicks: 900),
            Clip(assetID: asset.id, sourceDurationTicks: 3_000, timelineStartTicks: 3_000)
        ]
        if desk {
            clips.append(Clip(assetID: asset.id, sourceDurationTicks: 2_280, timelineStartTicks: 480, track: 1))
            clips.append(Clip(assetID: asset.id, sourceDurationTicks: 3_000, timelineStartTicks: 1_560, track: 2))
            clips.append(Clip(assetID: asset.id, sourceDurationTicks: 4_200, timelineStartTicks: 1_020, track: 3))
        }
        return Project(assets: [asset], clips: clips)
    }()

    var body: some View {
        VStack {
            HStack {
                Text(report)
                Button("Pending") { pending.toggle() }
            }
            if Self.desk {
                HStack {
                    Button("Small window") { testWidth = 274 }.accessibilityIdentifier("desk.small")
                    Button("Full window") { testWidth = .infinity }.accessibilityIdentifier("desk.large")
                    Button("Change type") { largeType.toggle() }.accessibilityIdentifier("desk.text")
                }
                .buttonStyle(.bordered)
                HStack {
                    Button("Move first") {
                        do {
                            var value = try ProjectHistory(Self.project)
                            try value.edit { $0.clips[0].timelineStartTicks = 2_300 }
                            history = value
                        } catch { report = "Move failed" }
                    }.accessibilityIdentifier("desk.move")
                    Button("Undo move") { history?.undo() }.accessibilityIdentifier("desk.undo")
                    Button("Redo move") { history?.redo() }.accessibilityIdentifier("desk.redo")
                    let edge = workspaceTick(CMTime(value: 159, timescale: 2_400), duration: 6_000)
                    let before = workspaceTick(CMTime(value: 157, timescale: 2_400), duration: 6_000)
                    Text(verbatim: "\(before) / \(edge)").accessibilityIdentifier("desk.rounding")
                }
            }
            ScrollView {
                TimelineWorkspace(project: snapshot, selectedID: selection ?? snapshot.clips.first?.id,
                                  player: player, seekPending: pending, choose: {
                    selection = $0.id
                    report = "Selected \($0.timelineStartTicks)"
                }, seek: { report = "Requested \($0)" }, compact: !Self.desk, keyboard: keys)
                    .frame(maxWidth: testWidth)
                    .modifier(FixtureTypeOverride(large: largeType))
            }
        }
    }
}

private struct FixtureTypeOverride: ViewModifier {
    @Environment(\.dynamicTypeSize) private var inherited
    let large: Bool
    func body(content: Content) -> some View {
        content.environment(\.dynamicTypeSize, large ? .accessibility2 : inherited)
    }
}
