// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

/// Profiles contain only shortcut bindings, never project or media information.
/// Imported layouts are previewed before either saving them or replacing active keys.
@MainActor
struct TimelineProfilesView: View {
    private typealias Profile = TimelineShortcutProfiles.Profile
    @ObservedObject var preferences: TimelineKeyPreferences
    @State private var name = ""
    @State private var importing = false
    @State private var exporting = false
    @State private var exportDocument: ProfileDocument?
    @State private var exportName = "Keyboard profile"
    @State private var preview: Preview?
    @State private var pendingRemoval: Profile?
    @State private var issue: String?
    @State private var previewIssue: String?
    @State private var importURL: URL?

    private struct Preview: Identifiable {
        let id = UUID()
        let title: String
        let baseline: TimelineKeyboard
        let proposed: TimelineKeyboard
        var imported: Profile?
    }

    var body: some View {
        List {
            if preferences.profilesUnavailable {
                Text(proText("The profile library could not be opened. Existing files have not been replaced."))
                    .foregroundStyle(.orange)
            } else {
                Section(proText("Save current layout")) {
                    TextField(proText("Profile name"), text: $name)
                        .autocorrectionDisabled().accessibilityIdentifier("timeline.profiles.name")
                    Button(proText("Save as profile")) {
                        do {
                            try preferences.add(Profile(name: name, layout: preferences.layout))
                            name = ""
                        } catch { failure(error) }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("timeline.profiles.save")
                }
                Section(proText("Saved profiles")) {
                    if preferences.profiles.profiles.isEmpty {
                        Text(proText("No saved keyboard profiles.")).foregroundStyle(.secondary)
                    }
                    ForEach(preferences.profiles.profiles, id: \.name) { profile in
                        HStack(spacing: 8) {
                            Button { show(profile.name, profile.layout) } label: {
                                HStack {
                                    Text(verbatim: profile.name)
                                    Spacer()
                                    if profile.layout == preferences.layout {
                                        Image(systemName: "checkmark").accessibilityLabel(proText("Matches current layout"))
                                    }
                                }.frame(minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityIdentifier("timeline.profiles.saved." + profile.name)
                            Menu { actions(for: profile) } label: {
                                Image(systemName: "ellipsis.circle")
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(proText("Profile actions") + " · " + profile.name)
                            .accessibilityIdentifier("timeline.profiles.actions." + profile.name)
                        }
                        .buttonStyle(.borderless)
                        .swipeActions { actions(for: profile) }
                        .contextMenu { actions(for: profile) }
                    }
                }
                Section {
                    Button(proText("Import profile from Files")) { importing = true }
                        .disabled(importURL != nil)
                    if importURL != nil { ProgressView() }
                    if let previous = preferences.profiles.previous, previous != preferences.layout {
                        Button(proText("Preview previous layout")) { show(proText("Previous layout"), previous) }
                            .accessibilityIdentifier("timeline.profiles.previous")
                    }
                } footer: {
                    Text(proText("Applying a profile changes keyboard shortcuts only. You can switch back to the previous layout."))
                }
            }
        }
        .navigationTitle(proText("Keyboard profiles"))
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            do { importURL = try result.get() }
            catch { failure(error) }
        }
        .task(id: importURL) {
            guard let url = importURL else { return }
            defer { if importURL == url { importURL = nil } }
            do {
                let candidate = try await Self.readProfile(url)
                try Task.checkCancellation()
                guard importURL == url else { return }
                show(candidate.name, candidate.layout, imported: candidate)
            } catch { if !Task.isCancelled { failure(error) } }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json,
                      defaultFilename: exportName) { result in
            if case .failure(let error) = result { failure(error) }
            exportDocument = nil
        }
        .sheet(item: $preview) { candidate in
            NavigationStack {
                List {
                    let changes = TimelineShortcutProfiles.changes(from: candidate.baseline, to: candidate.proposed)
                    Section(proText("Shortcut changes")) {
                        if changes.isEmpty { Text(proText("This matches the current layout.")) }
                        ForEach(changes, id: \.command) { change in
                            VStack(alignment: .leading) {
                                Text(change.command.title)
                                Text((change.before?.label ?? proText("Unassigned")) + " → " +
                                     (change.after?.label ?? proText("Unassigned")))
                                    .font(.subheadline.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Section {
                        if let imported = candidate.imported {
                            Button(proText("Save imported profile")) {
                                do { try preferences.add(imported); preview = nil }
                                catch { previewIssue = message(error) }
                            }
                        }
                        Button(proText("Apply this layout")) {
                            do {
                                try preferences.activate(candidate.proposed, replacing: candidate.baseline)
                                preview = nil
                            } catch { previewIssue = message(error) }
                        }
                        .disabled(changes.isEmpty || !preferences.canSave)
                        .accessibilityIdentifier("timeline.profiles.apply")
                    }
                }
                .navigationTitle(candidate.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button(proText("Close")) { preview = nil } }
                .alert(proText("Keyboard profiles"), isPresented: Binding(
                    get: { previewIssue != nil }, set: { if !$0 { previewIssue = nil } })) {
                        Button("OK") { previewIssue = nil }
                    } message: { Text(previewIssue ?? "") }
            }
        }
        .confirmationDialog(proText("Delete saved profile?"), isPresented: Binding(
            get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            titleVisibility: .visible, presenting: pendingRemoval) { profile in
                Button(proText("Delete"), role: .destructive) {
                    do { try preferences.remove(profile) } catch { failure(error) }
                }
                Button(proText("Cancel"), role: .cancel) {}
            } message: { profile in Text(verbatim: profile.name) }
        .alert(proText("Keyboard profiles"), isPresented: Binding(
            get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("OK") { issue = nil }
            } message: { Text(issue ?? "") }
    }

    private nonisolated static func readProfile(_ url: URL) async throws -> TimelineShortcutProfiles.Profile {
        try Task.checkCancellation()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try TimelineShortcutProfiles.Profile.read(from: url)
    }

    @ViewBuilder
    private func actions(for profile: Profile) -> some View {
        Button(proText("Export JSON"), systemImage: "square.and.arrow.up") { export(profile) }
        Button(proText("Delete"), systemImage: "trash", role: .destructive) { pendingRemoval = profile }
    }

    private func show(_ title: String, _ layout: TimelineKeyboard, imported: Profile? = nil) {
        previewIssue = nil
        preview = Preview(title: title, baseline: preferences.layout, proposed: layout, imported: imported)
    }

    private func export(_ profile: Profile) {
        do {
            exportDocument = ProfileDocument(data: try profile.json())
            exportName = profile.name
            exporting = true
        } catch { failure(error) }
    }

    private func failure(_ error: Error) {
        if (error as NSError).domain == NSCocoaErrorDomain,
           (error as NSError).code == NSUserCancelledError { return }
        issue = message(error)
    }

    private func message(_ error: Error) -> String {
        if let reason = error as? TimelineShortcutProfiles.Issue, reason == .stale {
            preferences.reload()
            return proText("Shortcut settings changed. Review the current layout and try again.")
        } else if let reason = error as? TimelineShortcutProfiles.Issue, reason == .duplicateName {
            return proText("This profile name is already in use.")
        } else if let reason = error as? TimelineShortcutProfiles.Issue, reason == .full {
            return proText("The profile library is full.")
        } else {
            return proText("The profile operation failed. Check the name or file, then try again.")
        }
    }
}

private struct ProfileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents,
              bytes.count <= TimelineShortcutProfiles.maximumProfileBytes else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
