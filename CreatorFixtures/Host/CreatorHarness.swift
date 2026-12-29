import AVFoundation
import SwiftUI
import EditingCore

// An isolated app built only by creator-fixture.yml. No access to editor storage.
@main
struct CreatorHarness: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--batch") {
                TimelineBatchFixture()
            } else {
                FixtureTimeline().preferredColorScheme(.dark)
            }
        }
    }
}

private struct FixtureTimeline: View {
    @State private var player = AVPlayer()
    @State private var selection: UUID?
    @State private var report = "Mounted"
    @State private var pending = false
    private static let project: Project = {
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
                }, seek: { report = "Requested \($0)" }, compact: true)
            }
        }
    }
}
