// SPDX-License-Identifier: MIT
import SwiftUI
import QuickLook
import EditingCore

private extension MediaTagFields.Field {
    func label(_ format: MediaTagFormat) -> String {
        switch self {
        case .title: tagText("Title")
        case .artist: format == .jpeg ? tagText("Creator") : tagText("Artist")
        case .album: tagText("Album")
        case .date: tagText("Date")
        case .genre: tagText("Genre")
        case .comment: format == .jpeg ? tagText("Caption") : tagText("Comment")
        case .copyright: tagText("Copyright")
        }
    }
}

@MainActor
struct MediaDetailsSheet: View {
    private enum Page: Hashable { case info, edit, changes }
    private struct Request {
        let id = UUID()
        let fields: MediaTagFields
    }

    private let origin: MediaDetailsOrigin

    init(asset: MediaAsset) { origin = .project(asset) }
    init(library item: SoundShelf.Item, store: SoundShelfStore) { origin = .library(item, store) }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var type
    @State private var page: Page = .info
    @State private var source: MediaDetailsSource?
    @State private var draft = MediaTagFields()
    @State private var loading = UUID()
    @State private var request: Request?
    @State private var file: TaggedMediaFile?
    @State private var problem: String?
    @State private var confirmDiscard = false
    @State private var confirmReset = false
    @State private var saving = false
    @State private var savedFiles: MediaTagFields?
    @State private var savedLibrary: MediaTagFields?

    private var needsConfirmation: Bool {
        !changes.isEmpty && savedFiles != draft && savedLibrary != draft
    }
    @State private var preview: URL?
    @FocusState private var focused: MediaTagFields.Field?

    private var changes: [MediaTagFields.Field] {
        guard let fields = source?.fields else { return [] }
        return draft.changes(from: fields)
    }

    private var invalid: [MediaTagFields.Field] {
        guard let format = source?.format else { return [] }
        return draft.invalidFields(in: format)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let source, source.fields != nil, request == nil, file == nil {
                    sections
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if let problem {
                            Label(problem, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).accessibilityIdentifier("tags.problem")
                        }
                        if let source {
                            if let file {
                                result(file, source: source)
                            } else if request != nil {
                                busy
                            } else {
                                content(source)
                            }
                        } else if problem != nil {
                            Button(proText("Try again")) { problem = nil; loading = UUID() }
                                .frame(minHeight: 44)
                        } else {
                            ProgressView(tagText("Reading local media")).frame(maxWidth: .infinity, minHeight: 96)
                        }
                    }
                    .frame(maxWidth: 620, alignment: .leading)
                    .padding(16).frame(maxWidth: .infinity)
                }
                .id(scrollID).scrollDismissesKeyboard(.immediately)
            }
            .background(palette.ground)
            .navigationTitle(tagText("Media details and tags"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Close")) {
                        if needsConfirmation { confirmDiscard = true }
                        else { close() }
                    }.accessibilityIdentifier("tags.close")
                }
                if focused != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(proText("Done")) { focused = nil }
                    }
                }
            }
        }
        .interactiveDismissDisabled(request != nil || saving || needsConfirmation)
        .onChange(of: page) { _, _ in focused = nil; problem = nil }
        .onChange(of: scene) { _, value in
            if value == .background && request != nil { cancel() }
        }
        .task(id: loading) { await inspect(loading) }
        .task(id: request?.id) {
            if let source, let request { await makeCopy(source, request) }
        }
        .quickLookPreview($preview)
        .fileExporter(isPresented: $saving, item: file, contentTypes: file.map { [$0.contentType] } ?? [],
                      defaultFilename: file?.url.deletingPathExtension().lastPathComponent,
                      onCompletion: { [url = file?.url] response in
            guard let url, file?.url == url else { return }
            switch response {
            case .success: savedFiles = draft
            case .failure(let error):
                if (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    problem = tagText("Could not save this copy. Choose another location.")
                }
            }
        })
        .alert(tagText("Discard your tag changes?"), isPresented: $confirmDiscard) {
            Button(tagText("Discard changes"), role: .destructive) { close() }
            Button(proText("Cancel"), role: .cancel) {}
        } message: {
            if file != nil {
                Text(tagText("This copy is temporary. Save it before closing to keep your changes."))
            }
        }
        .confirmationDialog(tagText("Reset all fields to the original?"), isPresented: $confirmReset, titleVisibility: .visible) {
            Button(tagText("Reset fields"), role: .destructive) {
                if let original = source?.fields { draft = original }
                page = .edit
            }
            Button(proText("Cancel"), role: .cancel) {}
        }
    }

    private var scrollID: String {
        if file != nil { return "result" }
        if request != nil { return "working" }
        if problem != nil { return "error" }
        return String(describing: page)
    }

    private var sections: some View {
        let buttons = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return buttons {
            section(.info, tagText("Details"), "info")
            section(.edit, tagText("Edit tags"), "edit")
            section(.changes, changes.isEmpty ? tagText("Review") : tagFormat("Review (%lld)", Int64(changes.count)), "review")
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private func section(_ target: Page, _ label: String, _ id: String) -> some View {
        Button {
            page = target
        } label: {
            Text(label).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(target == page ? palette.ground : palette.mint)
                .background(target == page ? palette.mint : palette.panel, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(page == target ? .isSelected : [])
        .accessibilityIdentifier("tags.section." + id)
    }

    @ViewBuilder
    private func content(_ input: MediaDetailsSource) -> some View {
        switch page {
        case .info: information(input)
        case .edit:
            if let format = input.format, let original = input.fields {
                Label(format.namespace, systemImage: "tag").font(.headline)
                Text(tagText("Only a new copy changes. Clear a field to remove that tag."))
                    .font(.subheadline).foregroundStyle(.secondary)
                ForEach(format.fields) { field in editor(field, format, original) }
                Button(tagText("Reset fields")) { confirmReset = true }
                    .disabled(changes.isEmpty).frame(minHeight: 44)
                Button(tagText("Review changes")) { page = .changes }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(changes.isEmpty)
            }
        case .changes:
            if let format = input.format, let original = input.fields {
                review(input, format: format, original: original)
            }
        }
    }

    @ViewBuilder
    private func information(_ input: MediaDetailsSource) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(origin.name, systemImage: origin.kind == .image ? "photo" : origin.kind == .audio ? "waveform" : "film")
                .font(.headline).lineLimit(2).truncationMode(.middle).accessibilityIdentifier("tags.filename")
            if case .library = origin {
                Text([tagText("Sound library file"), input.url.pathExtension.uppercased(), bytes(input.identity.bytes)]
                    .joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
                Text(tagText("File tags travel with a copy. Editing them leaves the name, favorites and search tags in your library unchanged."))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("tags.libraryNote")
            } else {
                Text(tagText("Full original") + " · " + bytes(input.identity.bytes))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let format = input.format, let original = input.fields {
                Label(format.namespace, systemImage: "tag").foregroundStyle(palette.mint)
                let existing = format.fields.filter { !original[$0].isEmpty }
                if existing.isEmpty { Text(tagText("No tags in this group yet.")).font(.subheadline) }
                ForEach(existing) { field in
                    row(field.label(format), value: original[field]).accessibilityIdentifier("tags.original." + field.rawValue)
                }
            } else {
                Label(tagText("Read only"), systemImage: "lock")
                    .accessibilityIdentifier("tags.readonly")
                Text(readOnlyReason(input)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        warning(input)
        lines(input.probe.technical, title: tagText("Technical details"))
        lines(input.probe.descriptive, title: tagText("Other metadata reported by the system"))
        if input.probe.incomplete {
            Text(tagText("Some fields are unavailable or shortened.")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func readOnlyReason(_ input: MediaDetailsSource) -> String {
        if input.format == nil { return tagText("Editing supports selected JPEG, WAV, MP4 and M4A originals.") }
        if input.format == .jpeg && input.identity.bytes > 32 * 1_024 * 1_024 {
            return tagText("JPEG editing is limited to 32 MiB.")
        }
        if input.identity.bytes > 2 * 1_024 * 1_024 * 1_024 {
            return tagText("This original exceeds the 2 GiB limit.")
        }
        return tagText("The file structure or tag encoding is not supported for editing.")
    }

    @ViewBuilder
    private func lines(_ rows: [MediaDetailsProbe.Line], title: String) -> some View {
        if !rows.isEmpty {
            Text(title).font(.headline)
            ForEach(rows) { item in
                row(tagText(item.key), value: item.value, group: item.namespace)
                Divider()
            }
        }
    }

    private func row(_ key: String, value: String, group: String = "") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: group.isEmpty ? key : key + " · " + group)
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Text(verbatim: value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func editor(_ field: MediaTagFields.Field, _ format: MediaTagFormat, _ original: MediaTagFields) -> some View {
        let changed = changes.contains(field)
        let bad = invalid.contains(field)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(field.label(format)).font(.subheadline.bold())
                Spacer()
                if changed {
                    Button {
                        draft[field] = original[field]
                    } label: {
                        Image(systemName: "arrow.uturn.backward").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(tagFormat("Restore %@", field.label(format)))
                    .accessibilityIdentifier("tags.restore." + field.rawValue)
                }
            }.frame(minHeight: 44)
            TextField(field.label(format), text: Binding(get: { draft[field] }, set: { value in
                // Keep oversized paste bounded and visibly invalid. Never
                // silently truncate it into a valid tag.
                let cap = format.limit(field) + 1
                draft[field] = String(value.unicodeScalars.prefix(cap))
            }), axis: field == .comment ? .vertical : .horizontal)
            .lineLimit(1...4).textFieldStyle(.roundedBorder)
            .frame(minHeight: 44).focused($focused, equals: field)
            .accessibilityIdentifier("tags.field." + field.rawValue)
            if changed || bad || focused == field {
                Text(tagFormat("%lld of %lld UTF-8 bytes", Int64(draft[field].utf8.count), Int64(format.limit(field))))
                    .font(.caption.monospacedDigit()).foregroundStyle(bad ? Color.orange : Color.secondary)
                if bad {
                    Text(tagText("Shorten the value or remove line breaks and control characters."))
                        .font(.caption).foregroundStyle(.orange).accessibilityIdentifier("tags.invalid." + field.rawValue)
                }
            }
        }
    }

    @ViewBuilder
    private func review(_ input: MediaDetailsSource, format: MediaTagFormat, original: MediaTagFields) -> some View {
        if changes.isEmpty {
            ContentUnavailableView(tagText("No changes yet"), systemImage: "tag")
            Button(tagText("Edit tags")) { page = .edit }.frame(minHeight: 44)
        } else {
            Label(format.namespace, systemImage: "tag").font(.headline)
            warning(input)
            if format == .movie {
                Text(tagText("A larger tag block can move the index to the end and delay streaming playback."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !invalid.isEmpty {
                Button(tagText("Correct highlighted fields")) { page = .edit }
                    .frame(minHeight: 44).foregroundStyle(.orange)
            }
            Button { problem = nil; request = Request(fields: draft) } label: {
                Label(tagText("Create verified copy"), systemImage: "doc.badge.plus")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).disabled(!invalid.isEmpty)
                .accessibilityIdentifier("tags.create")
            ForEach(changes) { field in
                let before = original[field].isEmpty ? tagText("Empty") : original[field]
                let after = draft[field].isEmpty ? tagText("Remove tag") : draft[field]
                VStack(alignment: .leading, spacing: 8) {
                    Text(field.label(format)).font(.headline)
                    row(tagText("Original"), value: before)
                    row(tagText("Copy"), value: after).foregroundStyle(palette.mint)
                        .accessibilityIdentifier("tags.after." + field.rawValue)
                }
                Divider()
            }
        }
    }

    private func warning(_ input: MediaDetailsSource) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if input.probe.locationDetected {
                Label(tagText("Location tag detected. Coordinates are hidden."), systemImage: "location.fill")
                    .foregroundStyle(.orange).accessibilityIdentifier("tags.location")
            }
            Text(tagText("Other metadata, including possible location data, stays in the copy. This does not anonymize the file."))
                .foregroundStyle(.secondary)
        }.font(.footnote)
    }

    private var busy: some View {
        VStack(spacing: 16) {
            ProgressView(tagText("Writing and checking the copy"))
            Button(proText("Cancel")) { cancel() }.frame(minHeight: 44).accessibilityIdentifier("tags.cancel")
        }.frame(maxWidth: .infinity, minHeight: 120)
    }

    @ViewBuilder
    private func result(_ output: TaggedMediaFile, source: MediaDetailsSource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(tagText("Verified copy"), systemImage: "checkmark.seal.fill")
                .font(.headline).foregroundStyle(palette.mint).accessibilityIdentifier("tags.ready")
            Text(verbatim: output.url.lastPathComponent).font(.headline)
            Text(bytes(output.bytes)).monospacedDigit()
            if needsConfirmation {
                Text(tagText("The original and your edit are unchanged. Save or share the copy before closing."))
                    .font(.subheadline)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .draggable(output)
        warning(source)
        ShareLink(item: output, preview: SharePreview(Text(verbatim: output.url.lastPathComponent),
                                                     icon: Image(systemName: "tag"))) {
            Label(tagText("Share copy"), systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).accessibilityIdentifier("tags.share")
        Button {
            guard output.current else { problem = MediaDetailsIssue.verification.errorDescription; return }
            problem = nil
            saving = true
        } label: {
            Label(proText("Save to Files"), systemImage: "folder").frame(maxWidth: .infinity, minHeight: 44)
        }.accessibilityIdentifier("tags.save")
        if savedFiles == draft { Label(tagText("Saved to Files"), systemImage: "checkmark") }
        if (output.kind == .audio || output.kind == .wave) && source.probe.libraryCompatible {
            let suggested = try? SoundShelf.suggestedName(for: draft, source: origin.libraryLabel, suffix: tagText("Tags"))
            SaveSoundButton(tagged: output, proposedName: suggested ?? soundText("New sound")) { kept in
                guard file?.url == output.url else { return }
                savedLibrary = kept ? draft : nil
            }
            .id(output.url)
            if savedLibrary == draft {
                Label(tagText("Saved in sound library"), systemImage: "checkmark.circle")
                    .accessibilityIdentifier("tags.kept")
            }
        }
        Button {
            if output.current { preview = output.url }
            else { problem = MediaDetailsIssue.verification.errorDescription }
        } label: {
            Label(tagText("Preview copy"), systemImage: "eye").frame(minHeight: 44)
        }.accessibilityIdentifier("tags.preview")
        Button(tagText("Return to tag editor")) {
            file = nil
            page = .edit
            problem = nil
        }.frame(minHeight: 44).accessibilityIdentifier("tags.back")
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private func inspect(_ id: UUID) async {
        do {
            let item = try await MediaDetailsService.shared.inspect(origin)
            guard !Task.isCancelled, loading == id else { return }
            source = item
            draft = item.fields ?? MediaTagFields()
        } catch {
            if !Task.isCancelled && loading == id { problem = (error as? MediaDetailsIssue ?? .unavailable).errorDescription }
        }
    }

    private func makeCopy(_ input: MediaDetailsSource, _ job: Request) async {
        do {
            let item = try await MediaDetailsService.shared.makeCopy(of: input, fields: job.fields)
            guard !Task.isCancelled, request?.id == job.id else { return }
            file = item
            request = nil
        } catch {
            guard !Task.isCancelled, request?.id == job.id else { return }
            problem = (error as? MediaDetailsIssue ?? .storage).errorDescription
            request = nil
        }
    }

    private func cancel() { request = nil }
    private func close() { cancel(); dismiss() }
}
