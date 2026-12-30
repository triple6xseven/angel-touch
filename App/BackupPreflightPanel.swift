// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Standalone handoff for the Projects sheet. The caller must bind the sheet
/// to the current draft ID and revision, then revalidate before writing.
struct BackupPreflightPanel: View {
    let project: Project
    let document: ProjectDocument?
    let title: String
    let continueBackup: ((BackupPreflight) -> Void)?
    private let inspect: @Sendable (Project, String) async throws -> BackupPreflight

    init(project: Project, title: String, continueBackup: ((BackupPreflight) -> Void)? = nil) {
        self.project = project
        self.document = nil
        self.title = title
        self.continueBackup = continueBackup
        inspect = { try await BackupPreflight.inspect(project: $0, title: $1) }
    }

    init(document:ProjectDocument,title:String,continueBackup:((BackupPreflight)->Void)?=nil) {
        self.document=document;self.project=document.activeProject;self.title=title
        self.continueBackup=continueBackup
        inspect={try await BackupPreflight.inspect(project:$0,title:$1)}
    }

    private struct Input: Equatable {
        let project: Project
        let document: ProjectDocument?
        let title: String
        let attempt: UUID
    }
    @State private var attempt = UUID()
    @State private var completed: Input?
    @State private var forwardedAttempt: UUID?
    @State private var report: BackupPreflight?

    var body: some View {
        let request = Input(project: project, document: document, title: title, attempt: attempt)
        Form {
            if completed == request {
                if let report {
                    BackupPreflightSummary(report: report)
                    if report.fitsFormat, let continueBackup {
                        Button("Create editable backup") {
                            guard completed == request, forwardedAttempt != request.attempt else { return }
                            forwardedAttempt = request.attempt
                            continueBackup(report)
                        }
                        .frame(minHeight: 44)
                        .disabled(forwardedAttempt == request.attempt)
                        .accessibilityIdentifier("backup.preflight.continue")
                    }
                } else {
                    Text("The backup check could not finish. Keep this draft and its originals.")
                }
                Button("Check again") { attempt = UUID() }.frame(minHeight: 44)
                    .accessibilityIdentifier("backup.preflight.retry")
            } else {
                ProgressView("Checking backup limits…")
            }
        }
        .navigationTitle("Backup check")
        .task(id: request) {
            completed = nil
            forwardedAttempt = nil
            report = nil
            do {
                let value:BackupPreflight
                if let document=request.document {value=try await BackupPreflight.inspect(document:document,title:request.title)}
                else{value=try await inspect(request.project,request.title)}
                try Task.checkCancellation()
                report = value
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                report = nil
            }
            completed = request
        }
    }
}

private struct BackupPreflightSummary: View {
    let report: BackupPreflight

    var body: some View {
        Section {
            Label(report.fitsFormat ? String(localized: "Within backup limits") : String(localized: "Backup needs attention"),
                  systemImage: report.fitsFormat ? "checkmark.circle" : "exclamationmark.triangle")
                .font(.headline)
                .accessibilityIdentifier("backup.preflight.result")
            LabeledContent("Originals", value: "\(report.originalCount) / \(PortableDraftManifest.maximumOriginals)")
            if let unused = report.unusedOriginals {
                LabeledContent("Outside the timeline", value: "\(unused)")
            }
            if report.unresolvedOriginals > 0 {
                LabeledContent("Unverified originals", value: "\(report.unresolvedOriginals)")
            }
            LabeledContent("Media · 4 GiB limit", value: bytes(report.payloadBytes))
            LabeledContent("Manifest · 8 MiB limit", value: bytes(report.manifestBytes.map { UInt64($0) }))
            LabeledContent("Archive with checksums", value: bytes(report.archiveBytes))
        } footer: {
            Text("All imported originals count across every sequence, including unused ones. These checks leave the editable project and its files intact.")
        }
        if report.fitsFormat {
            Section {
                Text("Allow room for the archive and another copy if you restore it. This check covers sizes only. The writer must still read and verify each original.")
            }
        } else {
            Section("What you can do") {
                ForEach(BackupPreflight.Issue.allCases.filter { report.issues.contains($0) }, id: \.self) {
                    Text(advice($0))
                        .accessibilityIdentifier("backup.preflight.issue." + $0.rawValue)
                }
                Text("Keep the app, draft and original files. You can export a movie as a viewing copy. A movie cannot restore an editable timeline.")
            }
        }
    }

    private func bytes(_ value: UInt64?) -> String {
        guard let value else { return String(localized: "Not measured") }
        return value.formatted() + " B"
    }

    private func advice(_ issue: BackupPreflight.Issue) -> String {
        switch issue {
        case .invalidProject: return String(localized: "The project failed validation. Keep the saved draft and try a known good backup.")
        case .invalidTitle: return String(localized: "Rename the draft using a short, single-line title.")
        case .originalCount: return String(localized: "This draft has too many originals. For a smaller backup, start a separate project with only the files you need. Duplicating the draft keeps every original.")
        case .payload: return String(localized: "The original media exceeds 4 GiB. Keep the draft and prepare a separate smaller project. Trimming clips leaves source file sizes unchanged.")
        case .manifest: return String(localized: "The project description exceeds 8 MiB. Keep the original and try a separate shorter edit with fewer cues or effects.")
        case .missing: return String(localized: "One or more originals are missing. Check the original files before trying again.")
        case .empty: return String(localized: "An original has no data. Recover a complete source before retrying.")
        case .unsafe: return String(localized: "A link or non-file was found in the media location. Use regular local originals.")
        case .unknown: return String(localized: "Some sizes were unavailable. Unlock the device and retry when all sources are accessible.")
        case .encoding: return String(localized: "The project could not be encoded for backup. Keep the current installation and draft.")
        }
    }
}

#if DEBUG
extension BackupPreflightPanel {
    fileprivate init(sample: BackupSample, onAccepted: @escaping () -> Void) {
        project = Project()
        document = nil
        title = sample.rawValue
        continueBackup = { _ in onAccepted() }
        inspect = { _, _ in
            let task = Task.detached(priority: .utility) { try sample.run() }
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
        }
    }
}

/// Synthetic metadata and actual project encoding. No originals are created.
fileprivate enum BackupSample: String, CaseIterable, Sendable {
    case full = "512 originals", over = "513 originals"
    case payload = "4 GiB", extraByte = "4 GiB + 1 B"
    case manifest = "8 MiB manifest", extraMetadata = "8 MiB manifest + 1 B"
    case unknown = "Unknown size"

    func run() throws -> BackupPreflight {
        let count = self == .over ? 513 : (self == .full ? 512 : 2)
        var assets = (0..<count).map { MediaAsset(filename: "clip-\($0).mov", kind: .video, durationTicks: 4_096) }
        var title = "A"
        if self == .manifest || self == .extraMetadata {
            for i in assets.indices {
                assets[i].captionCues = (0..<4_096).map {
                    CaptionCue(startTicks: Int64($0), durationTicks: 1, text: "a")
                }
            }
            let entries = assets.map { PortableDraftManifest.Original(id: $0.id, byteCount: 1) }
            let base = try PortableDraftManifest(title: title, project: Project(assets: assets), originals: entries)
            var remaining = PortableDraftManifest.maximumManifestBytes - (try base.encoded().count)
            for i in assets.indices {
                guard var cues = assets[i].captionCues else { throw PortableDraftManifest.Issue.invalidManifest }
                for j in cues.indices {
                    try Task.checkCancellation()
                    let added = min(remaining, CaptionCue.maximumTextUTF8Bytes - 1)
                    guard added >= 0 else { throw PortableDraftManifest.Issue.invalidManifest }
                    cues[j].text += String(repeating: "a", count: added)
                    remaining -= added
                }
                assets[i].captionCues = cues
            }
            guard remaining == 0 else { throw PortableDraftManifest.Issue.invalidManifest }
            if self == .extraMetadata { title += "A" }
        }
        return try BackupPreflight.evaluate(project: Project(assets: assets), title: title) { asset in
            guard asset.id == assets.first?.id else { return .bytes(1) }
            switch self {
            case .payload: return .bytes(PortableDraftManifest.maximumPayloadBytes - 1)
            case .extraByte: return .bytes(PortableDraftManifest.maximumPayloadBytes)
            case .unknown: return .unknown
            default: return .bytes(1)
            }
        }
    }
}

/// This host exercises the production panel and actual JSON size accounting.
/// Only the worker's original lengths and the confirmation callback are synthetic.
struct BackupPreflightFixture: View {
    @State private var sample = BackupSample.full
    @State private var confirmations = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Picker("Synthetic sizes", selection: $sample) {
                        ForEach(BackupSample.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("backup.fixture.sample")
                    Spacer()
                    Button("Next") {
                        let options = BackupSample.allCases
                        guard let current = options.firstIndex(of: sample) else { return }
                        sample = options[(current + 1) % options.count]
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("backup.fixture.next")
                }.padding(.horizontal)
                Text("Preview only · \(confirmations) confirmations")
                    .font(.footnote)
                    .accessibilityIdentifier("backup.fixture.confirmations")
                BackupPreflightPanel(sample: sample) { confirmations += 1 }
                    .id(sample)
            }
            .navigationTitle("Backup fixture")
        }
    }
}

#Preview("Backup limits") { BackupPreflightFixture() }
#endif
