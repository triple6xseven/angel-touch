// SPDX-License-Identifier: MIT
import Combine
import CryptoKit
import EditingCore
import Foundation
import SwiftUI

/// A separate DEBUG application target. No editor startup, media picker,
/// shared project, Photos import or production queue is involved.
@main
struct ExportHarness: App {
    var body: some Scene {
        WindowGroup { ExportHarnessRoot() }
    }
}

private struct FixtureIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
private struct ExportHarnessRoot: View {
    private let mode = ProcessInfo.processInfo.environment["EXPORT_FIXTURE"] ?? "mounted"
    @State private var session: SyntheticExportSession?
    @State private var report: String?
    @State private var started = false

    var body: some View {
        Group {
            if let report {
                ScrollView {
                    Text(verbatim: report).font(.body.monospaced()).padding()
                        .accessibilityIdentifier("fixture.report")
                }
            } else if let session {
                MountedExportHost(queue: session.queue, fixture: session, finish: finish)
            } else {
                ProgressView("Preparing synthetic export")
            }
        }
        .task {
            guard !started else { return }
            started = true
            do {
                switch mode {
                case "smoke": finish(.success(try await DebugExportStudioSmoke.run()))
                case "mounted", "recovery", "order":
                    session = try await SyntheticExportSession.make(recovery: mode == "recovery", order: mode == "order")
                default: throw FixtureIssue("Unknown fixture mode \(mode)")
                }
            } catch { finish(.failure(error)) }
        }
    }

    private func finish(_ result: Result<String, Error>) {
        guard report == nil else { return }
        let text: String
        switch result {
        case .success(let message): text = message
        case .failure(let error):
            let issue = error as NSError
            let underlying = (issue.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
            let details = [issue.localizedDescription, issue.localizedFailureReason, underlying,
                           String(reflecting: error)].compactMap { $0 }.joined(separator: " | ")
            text = "EXPORT_STUDIO_FAILURE [\(mode)] \(issue.domain) \(issue.code) | \(details)"
        }
        print(text)
        report = text
    }
}

@MainActor
private struct SyntheticExportSession {
    let root: URL
    let queue: BackgroundMovieQueue
    let source: BackgroundExportSnapshot?
    let originalHash: SHA256.Digest?
    let staged: [ExportJob]
    private static let sentinel = Data("deliberately invalid fixture journal".utf8)

    static func make(recovery: Bool, order: Bool) async throws -> Self {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("ExportHarness-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        if recovery {
            try sentinel.write(to: folder.appendingPathComponent("queue-v1.json"))
            try sentinel.write(to: folder.appendingPathComponent("unrelated.mp4"))
            let queue = BackgroundMovieQueue(directory: folder)
            guard queue.needsRecovery else { throw FixtureIssue("Malformed journal unexpectedly opened") }
            return Self(root: folder, queue: queue, source: nil, originalHash: nil, staged: [])
        }
        let png = folder.appendingPathComponent("Studio.png")
        try DebugRenderSmoke.fixture(to: png)
        let picture = try await MediaPipeline.importFile(png)
        let project = Project(assets: [picture], clips: [Clip(assetID: picture.id, sourceDurationTicks: 600)],
                              canvasWidth: 320, canvasHeight: 180)
        let snapshot = try BackgroundExportSnapshot(projectKey: UUID().uuidString, project: project)
        let queue = BackgroundMovieQueue(directory: folder)
        guard queue.ready else { throw FixtureIssue(queue.issue ?? "Cannot open the fixture queue") }
        if order {
            // A real interrupted attempt and a new variant, with no MP4 render.
            guard queue.enqueue(snapshot, presets: [.square]) else { throw ExportIssue.state }
            try queue.debugReopen()
            guard let stopped = queue.jobs.first, stopped.status == .interrupted, queue.retry(stopped.id),
                  queue.enqueue(snapshot, presets: [.original]) else { throw ExportIssue.state }
            queue.pause(true)
            guard queue.state.paused, queue.jobs.map(\.status) == [.retrying, .waiting] else {
                throw FixtureIssue(queue.issue ?? "Cannot stage the paused order fixture")
            }
        }
        return Self(root: folder, queue: queue, source: snapshot,
                    originalHash: SHA256.hash(data: try Data(contentsOf: png)), staged: queue.jobs)
    }

    func verifyOrder(releases: Int) throws -> String {
        let saved = try queue.debugStorage().restore()
        guard staged.count == 2, queue.jobs == Array(staged.reversed()),
              queue.state.paused, !queue.running, releases == 0, queue.receipts.isEmpty,
              saved.jobs.map(\.id) == queue.jobs.map(\.id), saved.paused,
              saved.jobs.map(\.status) == [.interrupted, .interrupted] else {
            throw FixtureIssue("Waiting order or paused state did not survive the journal round trip")
        }
        return "EXPORT_STUDIO_ORDER_V1 preserved the paused retry and variant IDs in the requested order"
    }

    func verifyRecovery() throws -> String {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        guard queue.ready, !queue.needsRecovery, queue.jobs.isEmpty,
              let backup = files.first(where: { $0.lastPathComponent.hasPrefix("preserved-") }),
              try Data(contentsOf: backup) == Self.sentinel,
              try Data(contentsOf: root.appendingPathComponent("unrelated.mp4")) == Self.sentinel,
              queue.savePreset("Recovered", width: 320, height: 180),
              try queue.debugStorage().restore().presets.map(\.name) == ["Recovered"]
        else { throw FixtureIssue(queue.issue ?? "Recovery lost a file or could not persist a fresh queue") }
        return "EXPORT_STUDIO_RECOVERY_V1 preserved journal and unrelated file, reopened fresh preset"
    }

    func verifyMovies(releases: Int) throws -> String {
        let files = try queue.debugStorage()
        let saved = try files.restore()
        let portrait = try ExportPreset(name: "Draft", width: 720, height: 1280)
        let presets: [ExportPreset] = [.original, portrait, .square, .original]
        guard let source, let picture = source.project.assets.first, let originalHash,
              saved.presets == [portrait], saved.jobs.map(\.preset) == presets,
              saved.jobs == queue.jobs, releases == 2, !queue.running, !saved.paused,
              Set(queue.receipts.map(\.url)).count == 4 else {
            throw FixtureIssue("Expected 4 unique receipts, Draft preset and 2 releases. Got \(saved.jobs.map(\.status)) and \(releases) releases")
        }
        let expected = [(320, 180), (720, 1280), (1080, 1080), (360, 200)]
        for (index, job) in saved.jobs.enumerated() {
            let frame = expected[index]
            guard files.verified(job), let result = job.result,
                  result.width == frame.0, result.height == frame.1, abs(result.seconds - 1) <= 0.1,
                  (index < 3 ? job.snapshot == source : job.snapshot.project.canvasWidth == 360) else {
                throw FixtureIssue("Receipt \(index) mismatched the expected source or \(frame). Got \(String(describing: job.result))")
            }
        }
        let original = try MediaPipeline.mediaURL(for: picture)
        guard SHA256.hash(data: try Data(contentsOf: original)) == originalHash else {
            throw FixtureIssue("The synthetic original changed")
        }
        return "EXPORT_STUDIO_MOUNTED_V1 4 verified movies, 2 releases, saved Draft and staged Square preserved the earlier snapshot"
    }

    func cleanUp() throws {
        if let asset = source?.project.assets.first { try MediaPipeline.discardUncommittedImport(asset) }
        try FileManager.default.removeItem(at: root)
    }
}

/// Mimic the existing editor's start / onFinished contract. The controls
/// inside the sheet are production ExportStudioView, including its form.
@MainActor
private struct MountedExportHost: View {
    @ObservedObject var queue: BackgroundMovieQueue
    let fixture: SyntheticExportSession
    let finish: (Result<String, Error>) -> Void
    @State private var presented = false
    @State private var edited = false
    @State private var holding = false
    @State private var released = 0

    private var status: String {
        let rows = queue.jobs.map(\.status.rawValue).joined(separator: ",")
        return "\(rows) | held=\(holding) running=\(queue.running) paused=\(queue.state.paused) released=\(released)"
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("Synthetic editor").font(.title2.bold())
            Text(verbatim: status).accessibilityIdentifier("fixture.status")
            Text(verbatim: queue.nextPresets.map(\.name).joined(separator: " + "))
                .accessibilityIdentifier("fixture.next")
            Button("Open Export Studio") { presented = true }.accessibilityIdentifier("fixture.open")
            if fixture.source != nil {
                Button("Submit current canvas") { submit() }
                    .disabled(holding || queue.running).accessibilityIdentifier("fixture.submit")
                Button(edited ? "Canvas 360×200" : "Change live canvas") { edited = true }
                    .disabled(edited).accessibilityIdentifier("fixture.edit")
            }
            Button("Verify persisted files") { verify() }
                .disabled(holding || queue.running).accessibilityIdentifier("fixture.verify")
        }
        .padding()
        .buttonStyle(.bordered)
        .sheet(isPresented: $presented) {
            ExportStudioView(queue: queue) { snapshot in
                guard let source = fixture.source else { return false }
                return snapshot.matches(projectKey: source.projectKey, project: live(source))
            }
        }
        .onChange(of: queue.issue) { _, issue in
            if let issue, !queue.needsRecovery { finish(.failure(FixtureIssue("\(status) | \(issue)"))) }
        }
    }

    private func live(_ snapshot: BackgroundExportSnapshot) -> Project {
        var project = snapshot.project
        if edited { project.canvasWidth = 360; project.canvasHeight = 200 }
        return project
    }

    private func submit() {
        guard let initial = fixture.source else { return }
        do {
            let source = edited
                ? try BackgroundExportSnapshot(projectKey: initial.projectKey, project: live(initial))
                : initial
            if released == 0 {
                // Hold only the first claim until XCUITest presses Pause.
                // No sleeps and no assumptions about simulator encode speed.
                queue.debugSnapshot = { @MainActor [weak queue] _ in
                    guard let queue else { return }
                    queue.debugSnapshot = nil
                    if queue.state.paused { return }
                    for await state in queue.$state.values where state.paused { return }
                }
            }
            guard queue.start(source, onFinished: {
                guard holding, !queue.running, queue.active == nil else {
                    finish(.failure(FixtureIssue("Early or duplicate render-slot release | \(status)")))
                    return
                }
                holding = false
                released += 1
            }) else { throw FixtureIssue(queue.issue ?? "Host start rejected | \(status)") }
            holding = true
            if released == 0 { presented = true }
        } catch { finish(.failure(error)) }
    }

    private func verify() {
        do {
            let proof: String
            if fixture.source == nil { proof = try fixture.verifyRecovery() }
            else if !fixture.staged.isEmpty { proof = try fixture.verifyOrder(releases: released) }
            else { proof = try fixture.verifyMovies(releases: released) }
            try fixture.cleanUp()
            finish(.success(proof))
        } catch { finish(.failure(error)) }
    }
}
