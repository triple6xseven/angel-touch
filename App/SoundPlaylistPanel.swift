// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

@MainActor
struct SoundPlaylistPanel: View {
    @Binding var bytes: Data
    @Binding var selected: UUID?
    let sounds: [SoundShelf.Item]
    let catalogue:SoundShelfSearch
    let seed: [UUID]?
    let store: SoundShelfStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.soundPlaylistDefaults) private var defaults
    @State private var focused: UUID?
    @State private var newName = ""
    @FocusState private var naming: Bool
    @State private var name = ""
    @State private var search = ""
    @State private var failure: String?
    @State private var confirmingDelete: UUID?
    @State private var savingAddition = false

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
            .disabled(savingAddition)
            .navigationTitle(soundText("Playlists"))
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.immediately)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if focused != nil {
                        Button(soundText("Back to playlists")) { focused = nil; search = ""; failure = nil }.disabled(savingAddition)
                    } else { Button(soundText("Close")) { dismiss() }.disabled(savingAddition) }
                }
                if focused != nil {
                    ToolbarItem(placement: .primaryAction) { EditButton().disabled(savingAddition) }
                } else if let book {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(soundText("Create")) { createPlaylist(book) }
                            .frame(minWidth: 44, minHeight: 44)
                            .disabled(!canCreate(book))
                            .accessibilityLabel(soundText("Create playlist"))
                            .accessibilityIdentifier("sound.playlists.create")
                    }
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
        .interactiveDismissDisabled(savingAddition)
        .onChange(of: bytes) { _, _ in
            if let focused, book?[focused] == nil { self.focused = nil }
        }
    }

    @ViewBuilder private func overview(_ book: SoundPlaylists) -> some View {
        Section {
            TextField(soundText("Playlist name"), text: $newName).textFieldStyle(.roundedBorder)
                .focused($naming)
                .submitLabel(.done)
                .onSubmit { naming = false }
                .accessibilityIdentifier("sound.playlists.name")
        } footer: { Text(soundText("Playlists reference local sounds without duplicating files.")) }
        if let seed {
            let lookup=soundByID
            Section {
                Text(soundFormat("%lld captured sounds in display order",Int64(seed.count))).font(.headline)
                ForEach(Array(seed.prefix(5)),id:\.self) { id in
                    Text(verbatim:lookup[id]?.title ?? soundText("Sound unavailable")).font(.subheadline)
                }
                if seed.count>5 { Text(soundFormat("%lld more sounds",Int64(seed.count-5))).font(.caption).foregroundStyle(.secondary) }
            } header: { Text(soundText("Add sounds to playlist")) }
              footer: { Text(soundText("The selection was captured when you opened this view. Existing playlist order is preserved.")) }
        }
        Section(soundText("Playlists")) {
            ForEach(book.playlists) { list in
                Button {
                    if let seed {
                        mutateAdding({ _=try $0.appendMembers(seed,in:list.id,expectedMembers:list.members) }) {
                            if seed.count>1 { selected=list.id;dismiss() }
                        }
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
                            let members=Set(list.members)
                            let adding=seed.filter { !members.contains($0) }.count
                            Label(soundFormat("Add %lld",Int64(adding)),systemImage:adding==0 ? "checkmark.circle.fill" : "plus.circle")
                                .font(.caption.weight(.medium))
                        } else { Image(systemName: "chevron.right") }
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(seed.map { ids in Set(ids).isSubset(of:Set(list.members)) } ?? false)
                .accessibilityIdentifier("sound.playlists.open." + list.id.uuidString)
            }
        }
    }

    private func canCreate(_ book: SoundPlaylists) -> Bool {
        !savingAddition && (try? SoundShelf.title(newName)) != nil &&
            book.playlists.count < SoundPlaylists.maximumPlaylists
    }

    private func createPlaylist(_ book: SoundPlaylists) {
        guard canCreate(book) else { return }
        naming = false
        let id = UUID()
        let title = newName
        if let seed, !seed.isEmpty {
            mutateAdding({ _ = try $0.create(name: title, id: id, members: seed) }) {
                newName = ""
                if seed.count > 1 { selected = id; dismiss() }
            }
        } else if mutate({ _ = try $0.create(name: title, id: id) }) {
            newName = ""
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
                _ = mutate { next in
                    guard next[list.id]?.members==list.members else { throw SoundShelf.Issue.stale }
                    try next.move(in:list.id,from:offsets,to:destination)
                }
            }
            .onDelete { offsets in
                let ids = offsets.compactMap { list.members.indices.contains($0) ? list.members[$0] : nil }
                guard ids.count == offsets.count else { return }
                _ = mutate { next in
                    guard next[list.id]?.members==list.members else { throw SoundShelf.Issue.stale }
                    for id in ids { try next.setMembership(id,in:list.id,included:false) }
                }
            }
        } header: { Text(soundText("Playlist order")) }
          footer: { Text(soundText("Tap Edit and drag to reorder. Removing a reference keeps the audio file.")) }
        Section {
            TextField(soundText("Find sounds to add"), text: $search)
                .accessibilityIdentifier("sound.playlists.find")
            let existing=Set(list.members)
            let matching=catalogue.results(query:search,favorites:false,sort:.recent).filter { !existing.contains($0.id) }
            if matching.count>1 {
                Button(soundFormat("Add %lld matching sounds",Int64(matching.count)),systemImage:"text.badge.plus") {
                    let ids=matching.map(\.id)
                    mutateAdding { _=try $0.appendMembers(ids,in:list.id,expectedMembers:list.members) }
                }.frame(minHeight:44).accessibilityIdentifier("sound.playlists.addMatching")
            }
            ForEach(matching) { item in
                Button {
                    mutateAdding { _=try $0.appendMembers([item.id],in:list.id,expectedMembers:list.members) }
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

    private func mutateAdding(_ change: @escaping @MainActor @Sendable (inout SoundPlaylists) throws -> Void,
                              onSuccess: @escaping @MainActor () -> Void = {}) {
        guard !savingAddition else { return }
        let expected=bytes
        savingAddition=true
        failure=nil
        Task {
            defer { savingAddition=false }
            do {
                _=try await store.commitPlaylistAddition { available in
                    try Task.checkCancellation()
                    let saved=try SoundPlaylistPreferences.update(expected,defaults:defaults,availableSoundIDs:available) { next in try change(&next) }
                    // Publish synchronously with the preference write; never
                    // overwrite a newer window's edit after the actor hop.
                    bytes=saved
                    return saved
                }
                onSuccess()
            } catch {
                report(error)
            }
        }
    }

    @discardableResult private func mutate(_ change: (inout SoundPlaylists) throws -> Void) -> Bool {
        do {
            bytes = try SoundPlaylistPreferences.update(bytes,defaults:defaults,change:change)
            failure = nil
            return true
        } catch {
            report(error)
            return false
        }
    }

    private func report(_ error: Error) {
        switch error as? SoundShelf.Issue {
        case .duplicate: failure = soundText("A playlist with that name already exists.")
        case .full: failure = soundText("Playlist limit reached.")
        case .stale: failure = soundText("Playlists changed in another window. Try again.")
        case .unavailable: failure = soundText("Some captured sounds are no longer available. Close and reopen the playlist selection.")
        case .corrupt: failure = soundText("Playlist data has not been overwritten.")
        default: failure = soundIssue(error)
        }
        if let fresh = defaults.data(forKey:SoundPlaylistPreferences.key) { bytes = fresh }
    }
}
