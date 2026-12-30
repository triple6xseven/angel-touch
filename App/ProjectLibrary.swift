import Foundation
import SwiftUI
import EditingCore
import UniformTypeIdentifiers

private enum ProjectOrder: CaseIterable {
    case recent, name, clips

    var title: LocalizedStringKey {
        switch self {
        case .recent: "Recently edited"
        case .name: "Name"
        case .clips: "Most clips"
        }
    }

    func precedes(_ a: WorkspaceDraft, _ b: WorkspaceDraft) -> Bool {
        switch self {
        case .name:
            let result = a.title.localizedStandardCompare(b.title)
            if result != .orderedSame { return result == .orderedAscending }
        case .clips:
            let lhs = a.clipCount ?? -1, rhs = b.clipCount ?? -1
            if lhs != rhs { return lhs > rhs }
        case .recent: break
        }
        return a.modified == b.modified ? a.id < b.id : a.modified > b.modified
    }
}

private struct DraftNaming: Identifiable {
    let id: String
    let title: String
    let copy: Bool
}

struct ProjectLibrary: View {
    @Environment(\.editorPalette) private var palette
    let drafts: [WorkspaceDraft]
    let busy: String?
    let newProject: () -> Void
    let home: () -> Void
    let settings: () -> Void
    let delete: (String) -> Void
    let open: (String) -> Void
    let studio: () -> Void
    let refresh: () -> Void
    let backup: (WorkspaceDraft) -> Void
    let restoreBackup: (URL) -> Void
    let backupReceipt: URL?
    let cancelOperation: () -> Void
    let reportIssue: (String) -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""
    @State private var order = ProjectOrder.recent
    @State private var naming: DraftNaming?
    @State private var pendingDeletion: WorkspaceDraft?
    @State private var pickingBackup = false

    private var results: [WorkspaceDraft] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return drafts.filter { text.isEmpty || $0.title.localizedStandardContains(text) }
            .sorted(by: order.precedes)
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationHeader
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    header
                    if let busy {
                        HStack { ProgressView(); Text(LocalizedStringKey(busy)).font(.subheadline) }
                    }
                    if let backupReceipt, FileManager.default.fileExists(atPath: backupReceipt.path) {
                        ShareLink(item: backupReceipt) {
                            Label("Share project backup", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .foregroundStyle(palette.ground)
                                .background(palette.mint, in: RoundedRectangle(cornerRadius: 12))
                        }
                        Text("Save the backup in Files. It contains original media and the editable timeline; it is not encrypted.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if drafts.isEmpty {
                        ContentUnavailableView("No saved projects", systemImage: "film.stack",
                                               description: Text("Create a new project to start editing your media."))
                    } else {
                        search
                        let visible = results
                        if visible.isEmpty {
                            ContentUnavailableView.search(text: query)
                        }
                        ForEach(visible) { draft in row(draft) }
                    }
                    PrivacyButton()
                    if let releases = URL(string: "https://github.com/triple6xseven/angel-touch/releases/latest") {
                        HStack(spacing:8) {
                            Link(destination: releases) {
                                Label("Check updates", systemImage: "arrow.down.app")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(minHeight: 44)
                            }.accessibilityHint("Open verified release downloads. Installation requires your Apple signature.")
                            Spacer(minLength:0)
                            if let version=Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String,
                               let build=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String {
                                Text("v"+version+" · "+build).font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Version "+version+", build "+build)
                            }
                        }
                    }
                }
                .padding(16).frame(maxWidth: 700).frame(maxWidth: .infinity)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(busy != nil)
        .safeAreaInset(edge: .bottom) {
            if busy != nil {
                Button("Cancel operation", action: cancelOperation)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.panel)
            }
        }
        .fileImporter(isPresented: $pickingBackup, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): restoreBackup(url)
            case .failure(let error):
                let e = error as NSError
                if !(e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError) {
                    reportIssue(error.localizedDescription)
                }
            }
        }
        .alert("Delete project?", isPresented: Binding(
            get: { pendingDeletion != nil },
            set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { draft in
            Button("Delete project", role: .destructive) {
                pendingDeletion = nil
                delete(draft.id)
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: { draft in
            Text("Delete “\(draft.title)”? Your original media and other projects will stay intact.")
        }
        .sheet(item: $naming) { action in
            DraftNameEditor(action: action) {
                query = ""
                refresh()
            }
            .presentationDetents([.medium, .large])
        }
    }

    private var navigationHeader: some View {
        HStack(alignment:.center,spacing:12) {
            Button(action:home) {
                Image(systemName:"chevron.left")
                    .font(.system(size:17,weight:.semibold))
                    .foregroundStyle(palette.mint)
                    .frame(width:44,height:44)
                    .modifier(EditorGlass(radius:15))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Home")
            .accessibilityIdentifier("projects.home")
            VStack(alignment:.leading,spacing:4) {
                Text("Projects")
                    .font(.title2.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(typeSize.isAccessibilitySize ? nil:1)
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:5) {
                        draftCount
                        Text("·").accessibilityHidden(true)
                        Text("Autosaved")
                    }
                    draftCount
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityElement(children:.combine)
            }
            Spacer(minLength:0)
            Button(action:settings) {
                Image(systemName:"gearshape")
                    .font(.system(size:19,weight:.medium))
                    .frame(width:44,height:44)
                    .modifier(EditorGlass(radius:15))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("projects.settings")
        }
        .padding(.horizontal,16).padding(.vertical,8)
        .frame(maxWidth:700).frame(maxWidth:.infinity)
    }

    private var draftCount: some View {
        HStack(spacing:5) {
            Circle().fill(palette.mint).frame(width:6,height:6).accessibilityHidden(true)
            Text("Local drafts: \(drafts.count)").monospacedDigit()
                .accessibilityLabel("Saved projects: \(drafts.count), automatically saved")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
            layout {
                Button(action: newProject) {
                    Label("New project", systemImage: "plus")
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(palette.ground)
                        .background(palette.mint, in: RoundedRectangle(cornerRadius: 14))
                }
                Button(action: studio) {
                    Label("Photo studio", systemImage: "camera.filters")
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(palette.lavender)
                        .background(palette.panel, in: RoundedRectangle(cornerRadius: 14))
                }
            }.buttonStyle(.plain).font(.subheadline.weight(.bold))
            Button { pickingBackup = true } label: {
                Label("Restore project backup", systemImage: "tray.and.arrow.down")
                    .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
            }.buttonStyle(.plain)
        }
    }

    private var search: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search projects", text: $query).submitLabel(.search)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("Clear search")
                }
            }
            .padding(.leading, 12).frame(minHeight: 46)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 13))
            Menu {
                Picker("Sort projects", selection: $order) {
                    ForEach(ProjectOrder.allCases, id: \.self) { item in Text(item.title).tag(item) }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down").font(.headline)
                    .frame(width: 46, height: 46)
                    .background(palette.raised, in: RoundedRectangle(cornerRadius: 13))
            }.accessibilityLabel("Sort projects").accessibilityValue(Text(order.title))
        }.buttonStyle(.plain)
    }

    private func row(_ draft: WorkspaceDraft) -> some View {
        HStack(spacing: 4) {
            Button { open(draft.id) } label: {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        Group {
                            if let cover = draft.cover {
                                TimelineThumbnailView(asset: cover.asset, sourceTick: cover.tick)
                            } else {
                                Image(systemName: draft.clipCount == nil ? "exclamationmark.triangle"
                                      : (draft.clipCount == 0 ? "film.stack" : "waveform"))
                                    .font(.title2).foregroundStyle(palette.lavender)
                            }
                        }
                        .frame(width: 76, height: 68)
                        .background(palette.raised).clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(draft.title).font(.headline).lineLimit(2)
                        if let count = draft.clipCount {
                            let metadata = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3)) : AnyLayout(HStackLayout(spacing: 8))
                            metadata {
                                Text("Clips · \(count)")
                                if count > 0 { Text(duration(draft.durationTicks)).monospacedDigit() }
                            }.font(.caption.weight(.medium)).foregroundStyle(palette.mint)
                        } else { Text("Recovery required").foregroundStyle(.orange).font(.caption) }
                        Text(draft.modified.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            if draft.clipCount != nil {
                Menu {
                    Button("Rename", systemImage: "pencil") {
                        naming = DraftNaming(id: draft.id, title: draft.title, copy: false)
                    }
                    Button("Save a copy", systemImage: "doc.on.doc") {
                        naming = DraftNaming(id: draft.id, title: draft.title, copy: true)
                    }
                    Button("Create project backup", systemImage: "tray.and.arrow.up") {
                        backup(draft)
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.headline)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Options for \(draft.title)")
            }
            Button(role: .destructive) { pendingDeletion = draft } label: {
                Image(systemName: "trash").font(.subheadline.weight(.medium))
                    .foregroundStyle(.red)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("Delete project: \(draft.title)")
        }
        .buttonStyle(.plain).padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 10)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func duration(_ ticks: Int64) -> String {
        let seconds = ticks / Int64(Project.timescale)
        return String(format: "%lld:%02lld", seconds / 60, seconds % 60)
    }
}

private struct DraftNameEditor: View {
    let action: DraftNaming
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @State private var issue: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Project name", text: $text).focused($focused)
                        .submitLabel(.done).onSubmit(save)
                } footer: {
                    if WorkspaceProjects.validTitle(text) == nil {
                        Text("Use 1 to 80 characters on a single line.")
                    } else if action.copy {
                        Text("The copy has its own timeline and shares the original media.")
                    }
                }
                if let issue { Text(issue).foregroundStyle(.orange) }
            }.disabled(saving)
            .navigationTitle(action.copy ? Text("Save a copy") : Text("Rename"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving { ProgressView() }
                    else {
                        Button("Save", action: save).disabled(WorkspaceProjects.validTitle(text) == nil)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onAppear {
            text = action.copy ? String(localized: "\(String(action.title.prefix(70))) copy") : action.title
            focused = true
        }
    }

    private func save() {
        guard !saving, let name = WorkspaceProjects.validTitle(text) else { return }
        saving = true
        let id = action.id, copy = action.copy
        Task {
            defer { saving = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    if copy { _ = try WorkspaceProjects.duplicate(id, title: name) }
                    else { try WorkspaceProjects.rename(id, title: name) }
                }.value
                saved()
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}
