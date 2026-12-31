// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

// Debug-only host. The fixture mounts the real panel without opening editor storage.
@main
struct BackupHarness: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--originals") {
                BackupOriginalsFixture()
            } else {
                BackupPreflightFixture()
            }
            #endif
        }
    }
}

#if DEBUG
/// The real review sheet with synthetic metadata. No file or editor access.
private struct BackupOriginalsFixture: View {
    private static let report: BackupPreflight = {
        let missing = MediaAsset(filename: "offline-hero.mov", kind: .video, durationTicks: 600)
        let largest = MediaAsset(filename: "camera-master.mov", kind: .video, durationTicks: 600)
        let unused = MediaAsset(filename: "outtake.mov", kind: .video, durationTicks: 600)
        let unknown = MediaAsset(filename: "atmosphere.wav", kind: .audio, durationTicks: 600)
        let project = Project(assets: [missing, largest, unused, unknown], clips: [
            Clip(assetID: missing.id, sourceDurationTicks: 600),
            Clip(assetID: largest.id, sourceDurationTicks: 600, timelineStartTicks: 600),
            Clip(assetID: missing.id, sourceDurationTicks: 600, timelineStartTicks: 1200)
        ])
        do {
            return try BackupPreflight.evaluate(project: project, title: "Preview") { asset in
                if asset.id == missing.id { return .missing }
                if asset.id == largest.id { return .bytes(8_388_608) }
                if asset.id == unused.id { return .bytes(2_097_152) }
                return .unknown
            }
        } catch { preconditionFailure("Invalid originals fixture: \(error)") }
    }()

    var body: some View {
        NavigationStack {
            Form { BackupOriginalsButton(report: Self.report) }
        }
    }
}
#endif
