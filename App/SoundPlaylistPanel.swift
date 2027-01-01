// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

@MainActor
struct SoundPlaylistPanel: View {
    @Binding var bytes: Data
    @Binding var selected: UUID?
    let sounds: [SoundShelf.Item]
    let seed: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @State private var focused: UUID?
    @State private var newName = ""
    @State private var name = ""
    @State private var search = ""
    @State private var failure: String?
    @State private var confirmingDelete: UUID?

    private var book: SoundPlaylists? { try? SoundPlaylistPreferences.decode(bytes) }
    private var soundByID: [UUID: SoundShelf.Item] {
        Dictionary(sounds.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        NavigationStack {
            List {
                if let book {
                    if let focused, let list = book[focused] {
                        detail(list)
                    } else {
                        overview(book)
                    }
                } else {
                    ContentUnavailableView(soundText("Playlists could not be read"), systemImage: "exclamationmark.triangle",
                                           description: Text(soundText("Your library files are unchanged. Playlist data has not been overwritten.")))
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        .accessibilityIdentifier("sound.playlists.error")
                }
            }
            .navigationTitle(soundText("Playlists"))
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.immediately)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if focused != nil {
                        Button(soundText("Back to playlists")) { focused = nil; search = ""; failure = nil }
                    } else { Button(soundText("Close")) { dismiss() } }
                }
                if focused != nil {
                    ToolbarItem(placement: .primaryAction) { EditButton() }
                }
            }
            .confirmationDialog(soundText("Delete playlist?"), isPresented: Binding(
                get: { confirmingDelete != nil }, set: { if !$0 { confirmingDelete = nil } }),
                titleVisibility: .visible, presenting: confirmingDelete) { id in
                Button(soundText("Delete playlist"), role: .destructive) {
                    if mutate({ try $0.delete(id) }) {
                        if selected == id { selected = nil }
                        focused = nil
                    }
                    confirmingDelete = nil
                }
                Button(soundText("Cancel"), role: .cancel) { confirmingDelete = nil }
            } message: { _ in Text(soundText("Sounds and project copies will stay in place.")) }
        }
        .onChange(of: bytes) { _, _ in
            if let focused, book?[focused] == nil { self.focused = nil }
        }
    }

    @ViewBuilder private func overview(_ book: SoundPlaylists) -> some View {
        Section {
            TextField(soundText("Playlist name"), text: $newName).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("sound.playlists.name")
            Button(soundText("Create playlist"), systemImage: "plus.circle") {
                if mutate({ _ = try $0.create(name: newName, members: seed.map { [$0] } ?? []) }) {
                    newName = ""
                }
            }
            .frame(minHeight: 44)
            .disabled((try? SoundShelf.title(newName)) == nil || book.playlists.count >= SoundPlaylists.maximumPlaylists)
            .accessibilityIdentifier("sound.playlists.create")
        } footer: { Text(soundText("Playlists reference local sounds without duplicating files.")) }
        if let seed, let item = soundByID[seed] {
            Section { Text(item.title).font(.headline) } header: { Text(soundText("Add sound to playlist")) }
        }
        Section(soundText("Playlists")) {
            ForEach(book.playlists) { list in
                Button {
                    if let seed {
                        _ = mutate { try $0.setMembership(seed, in: list.id, included: true) }
                    } else {
                        focused = list.id; name = list.name; search = ""; failure = nil
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: list.name).font(.headline)
                            Text(soundFormat("%lld sounds", Int64(list.members.count)))
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        Spacer()
                        if let seed {
                            Image(systemName: list.members.contains(seed) ? "checkmark.circle.fill" : "plus.circle")
                        } else { Image(systemName: "chevron.right") }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(seed.map { list.members.contains($0) } ?? false)
                .accessibilityIdentifier("sound.playlists.open." + list.id.uuidString)
            }
        }
    }

    @ViewBuilder private func detail(_ list: SoundPlaylists.Playlist) -> some View {
        Section {
            Button(soundText("Use playlist"), systemImage: "music.note.list") {
                selected = list.id; dismiss()
            }.frame(minHeight: 44).accessibilityIdentifier("sound.playlists.use")
            HStack {
                TextField(soundText("Playlist name"), text: $name)
                    .accessibilityIdentifier("sound.playlists.rename")
                Button(soundText("Save name")) {
                    if mutate({ try $0.rename(list.id, to: name) }) { name = bookName(list.id) ?? name }
                }.disabled(name == list.name || (try? SoundShelf.title(name)) == nil)
            }.frame(minHeight: 44)
        }
        Section {
            let lookup = soundByID
            ForEach(list.members, id: \.self) { id in
                Label(lookup[id]?.title ?? soundText("Sound unavailable"), systemImage: lookup[id] == nil ? "exclamationmark.circle" : "waveform")
                    .foregroundStyle(lookup[id] == nil ? Color.orange : Color.primary)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("sound.playlists.member." + id.uuidString)
            }
            .onMove { offsets, destination in
                _ = mutate { try $0.move(in: list.id, from: offsets, to: destination) }
            }
            .onDelete { offsets in
                let ids = offsets.compactMap { list.members.indices.contains($0) ? list.members[$0] : nil }
                guard ids.count == offsets.count else { return }
                _ = mutate { next in
                    for id in ids { try next.setMembership(id, in: list.id, included: false) }
                }
            }
        } header: { Text(soundText("Playlist order")) }
          footer: { Text(soundText("Tap Edit and drag to reorder. Removing a reference keeps the audio file.")) }
        Section {
            TextField(soundText("Find sounds to add"), text: $search)
                .accessibilityIdentifier("sound.playlists.find")
            let existing = Set(list.members)
            let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
            ForEach(sounds.filter { !existing.contains($0.id) && (term.isEmpty || $0.title.localizedCaseInsensitiveContains(term)) }) { item in
                Button {
                    _ = mutate { try $0.setMembership(item.id, in: list.id, included: true) }
                } label: {
                    HStack { Text(verbatim: item.title).lineLimit(2); Spacer(); Image(systemName: "plus.circle") }
                        .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain)
                 .accessibilityIdentifier("sound.playlists.add." + item.id.uuidString)
            }
        } header: { Text(soundText("Add sounds")) }
        Section {
            Button(soundText("Delete playlist"), systemImage: "trash", role: .destructive) { confirmingDelete = list.id }
                .frame(minHeight: 44)
        }
    }

    private func bookName(_ id: UUID) -> String? { book?[id]?.name }

    @discardableResult private func mutate(_ change: (inout SoundPlaylists) throws -> Void) -> Bool {
        do {
            bytes = try SoundPlaylistPreferences.update(bytes, change: change)
            failure = nil
            return true
        } catch {
            switch error as? SoundShelf.Issue {
            case .duplicate: failure = soundText("A playlist with that name already exists.")
            case .full: failure = soundText("Playlist limit reached.")
            case .stale: failure = soundText("Playlists changed in another window. Try again.")
            case .corrupt: failure = soundText("Playlist data has not been overwritten.")
            default: failure = soundIssue(error)
            }
            if let fresh = UserDefaults.standard.data(forKey: SoundPlaylistPreferences.key) { bytes = fresh }
            return false
        }
    }
}
