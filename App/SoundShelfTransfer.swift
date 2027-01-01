// SPDX-License-Identifier: MIT
import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers
import Darwin
import EditingCore

func soundText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "SoundLibrary", comment: "")
}

func soundFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: soundText(key), locale: Locale.current, arguments: arguments)
}

func soundIssue(_ error: Error) -> String {
    guard let issue = error as? SoundShelf.Issue else {
        return soundText("The sound could not be opened. Check the local file and try again.")
    }
    switch issue {
    case .invalidTitle: return soundText("Enter a name between 1 and 80 characters.")
    case .invalidTags: return soundText("Enter up to 12 tags of 1–24 characters, separated by commas.")
    case .unsupported: return soundText("Choose a supported local sound with one audio track and no video.")
    case .duplicate: return soundText("This recording is already in your library.")
    case .tooLarge: return soundText("Choose a sound up to 2 GiB.")
    case .full: return soundText("The library limit is 2,048 sounds or 8 GiB. Free some space before adding another copy.")
    case .stale: return soundText("Another window changed this sound. Refresh the library and try again.")
    case .corrupt: return soundText("Library data could not be verified. Your files have been kept.")
    case .unavailable: return soundText("The file is unavailable. Download it to this device in Files and try again.")
    case .writeFailed: return soundText("Could not save this sound. Check storage and try again.")
    case .busy: return soundText("The library is in use. Try again after the current operation finishes.")
    }
}

/// A host can opt into its ordinary, undoable audio import. The closure must
/// validate the live project before saving, and copy the library file.
struct SoundShelfInsertion: Sendable {
    let insert: @MainActor @Sendable (URL) async throws -> Void
    let insertBatch: (@MainActor @Sendable ([URL]) async throws -> Void)?
    let destination: (@MainActor @Sendable () -> SoundTimelineDestination?)?
    init(_ insert: @escaping @MainActor @Sendable (URL) async throws -> Void) {
        self.insert = insert
        insertBatch = nil
        destination = nil
    }
    init(destination: @escaping @MainActor @Sendable () -> SoundTimelineDestination?, insert: @escaping @MainActor @Sendable (URL) async throws -> Void,
         insertBatch: @escaping @MainActor @Sendable ([URL]) async throws -> Void) {
        self.insert = insert
        self.insertBatch = insertBatch
        self.destination = destination
    }
}

private struct ShelfInsertionKey: EnvironmentKey {
    static let defaultValue: SoundShelfInsertion? = nil
}
private struct ShelfStoreKey: EnvironmentKey {
    static let defaultValue = SoundShelfStore.shared
}
private struct PlaylistDefaultsKey: EnvironmentKey {
    static let defaultValue = UserDefaults.standard
}
extension EnvironmentValues {
    var soundShelfInsertion: SoundShelfInsertion? {
        get { self[ShelfInsertionKey.self] }
        set { self[ShelfInsertionKey.self] = newValue }
    }
    var soundShelfStore: SoundShelfStore {
        get { self[ShelfStoreKey.self] }
        set { self[ShelfStoreKey.self] = newValue }
    }
    var soundPlaylistDefaults:UserDefaults {
        get { self[PlaylistDefaultsKey.self] }
        set { self[PlaylistDefaultsKey.self]=newValue }
    }
}

struct SoundShelfTransfer: Transferable {
    let item: SoundShelf.Item
    let store: SoundShelfStore

    static var transferRepresentation: some TransferRepresentation {
        // Resolve through the store at the moment of transfer. A stale card
        // never exports a replacement file. No title, digest or tags travel.
        FileRepresentation(exportedContentType: .audio) { (value: Self) in
            let url = try await value.store.url(for: value.item)
            return SentTransferredFile(url, allowAccessingOriginalFile: false)
        }
        .suggestedFileName { item in
            "Angel-Sound." + (item.item.filename.split(separator: ".").last.map(String.init) ?? "audio")
        }
    }
}

/// An incoming provider owns its file only for the lifetime of the import
/// callback. Keep a private short-lived copy until the library admits it.
final class SoundShelfDrop: Transferable, @unchecked Sendable {
    let url: URL
    let title: String
    private let owner: AudioShareDirectory
    private init(url: URL, owner: AudioShareDirectory, title: String) {
        self.url = url
        self.owner = owner
        self.title = title
    }
    deinit { owner.discardUnpublished(url) }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .audio) { received in
            try await SoundShelfDrop.stage(received.file)
        }
    }

    private static func stage(_ source: URL) async throws -> SoundShelfDrop {
        let suffix = try SoundShelf.fileExtension(source.pathExtension)
        let owner = try AudioShareDirectory()
        let url = owner.url.appendingPathComponent("Sound." + suffix)
        let name = String(source.deletingPathExtension().lastPathComponent.prefix(SoundShelf.maximumTitleLength))
        let title = (try? SoundShelf.title(name)) ?? soundText("New sound")
        var kept = false
        defer { if !kept { owner.discardUnpublished(url) } }
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw SoundShelf.Issue.writeFailed }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        _ = try await SoundShelfStorage.importFile(source, to: file, remaining: SoundShelf.maximumFileBytes)
        try Task.checkCancellation()
        guard owner.matches else { throw SoundShelf.Issue.writeFailed }
        kept = true
        return SoundShelfDrop(url: url, owner: owner, title: title)
    }
}

/// Save the exact checked file shown next to the button. The project is
/// unchanged. Naming the library item never renames the sender's file.
@MainActor
struct SaveSoundButton: View {
    private let url: URL
    private let proposedName: String
    private let current: @Sendable () -> Bool
    private let onRetentionChanged: (Bool) -> Void

    init(item: SharedAudioFile, proposedName: String? = nil,
         onRetentionChanged: @escaping (Bool) -> Void = { _ in }) {
        url = item.url
        self.proposedName = proposedName ?? item.plan.map {
            soundFormat("Track %lld", Int64($0.ordinal))
        } ?? soundText("Clip audio")
        current = { item.isCurrent }
        self.onRetentionChanged = onRetentionChanged
    }

    /// Retain the checked tag copy's own lease, including during an async add.
    init(tagged: TaggedMediaFile, proposedName: String, onRetentionChanged: @escaping (Bool) -> Void) {
        url = tagged.url
        self.proposedName = proposedName
        current = { (tagged.kind == .wave || tagged.kind == .audio) && tagged.current }
        self.onRetentionChanged = onRetentionChanged
    }

    @Environment(\.soundShelfStore) private var store
    @State private var adding = false
    @State private var naming = false
    @State private var name = ""
    @State private var saved: SoundShelf.Item?
    @State private var failure: String?
    @State private var browsing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if saved != nil {
                    onRetentionChanged(false)
                    browsing = true
                }
                else {
                    if name.isEmpty {
                        name = proposedName
                    }
                    naming = true
                }
            } label: {
                Label(saved == nil ? soundText("Add to sound library") : soundText("Open sound library"),
                      systemImage: saved == nil ? "music.note.list" : "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(adding)
            .accessibilityIdentifier(saved == nil ? "sound.copy" : "sound.browse")
            if adding { ProgressView(soundText("Checking the copy")) }
            if let failure {
                Text(failure).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("sound.copy.issue")
            }
        }
        .alert(soundText("Add to sound library"), isPresented: $naming) {
            TextField(soundText("Sound name"), text: $name)
            Button(soundText("Cancel"), role: .cancel) {}
            Button(soundText("Save copy")) {
                failure = nil
                adding = true
            }.disabled((try? SoundShelf.title(name)) == nil)
        } message: { Text(soundText("Name this local copy. You can rename it later.")) }
        .task(id: adding) {
            guard adding else { return }
            defer { adding = false }
            do {
                guard current() else { throw SoundShelf.Issue.unavailable }
                saved = try await store.add(url, title: name, validating: current)
                onRetentionChanged(true)
            } catch {
                if !Task.isCancelled { failure = soundIssue(error) }
            }
        }
        .task(id: browsing) {
            guard !browsing, let prior = saved else { return }
            // The user may remove the new sound or reimport the same bytes
            // in the nested library. Keep the export available either way.
            do {
                let rows = try await store.list()
                guard !Task.isCancelled, !browsing, saved?.id == prior.id else { return }
                saved = rows.first { $0.digest == prior.digest }
                onRetentionChanged(saved != nil)
            } catch {
                guard !Task.isCancelled, !browsing, saved?.id == prior.id else { return }
                saved = nil
                onRetentionChanged(false)
                failure = soundIssue(error)
            }
        }
        .sheet(isPresented: $browsing) { SoundShelfView() }
    }
}
