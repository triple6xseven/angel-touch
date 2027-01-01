// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

@MainActor
struct SoundShelfRow: View {
    let item: SoundShelf.Item
    let store: SoundShelfStore
    let isCurrent: Bool
    let playing: Bool
    let compact: Bool
    let play: () -> Void
    let favorite: () -> Void
    let edit: () -> Void
    let convert: () -> Void
    let process: () -> Void
    let showDetails: () -> Void
    let remove: () -> Void
    let insert: (() -> Void)?
    let playlist: () -> Void

    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type

    private var transfer: SoundShelfTransfer { SoundShelfTransfer(item: item, store: store) }
    private var metadata: String {
        let duration = Int(item.duration.rounded())
        let length = String(format: "%d:%02d", duration / 60, duration % 60)
        let format = (item.filename.split(separator: ".").last.map(String.init) ?? "").uppercased()
        let bytes = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
        return [length, format, bytes].joined(separator: " · ")
    }

    var body: some View {
        let narrow = compact || type.isAccessibilitySize
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 4))
        layout {
            Button(action: play) {
                HStack(spacing: 10) {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(isCurrent ? palette.ground : palette.mint)
                        .frame(width: 42, height: 42)
                        .background(isCurrent ? palette.mint : palette.raised, in: Circle())
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            if item.favorite && narrow {
                                Image(systemName: "star.fill").font(.caption).foregroundStyle(palette.lavender)
                            }
                            Text(verbatim: item.title).font(.subheadline.weight(.semibold))
                                .lineLimit(type.isAccessibilitySize ? nil : 2).truncationMode(.middle)
                        }
                        Text(verbatim: metadata).foregroundStyle(.secondary)
                            .font(.caption.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                        if !item.tags.isEmpty {
                            Text(verbatim: item.tags.joined(separator: " · "))
                                .font(.caption).foregroundStyle(palette.lavender)
                                .lineLimit(type.isAccessibilitySize ? nil : 2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 52).contentShape(Rectangle())
            }
            .accessibilityLabel(item.title)
            .accessibilityValue(metadata + (item.favorite ? " · " + soundText("Favorite") : ""))
            .accessibilityHint(playing ? soundText("Pause sound") : soundText("Play sound"))
            .accessibilityAddTraits(isCurrent ? .isSelected : [])
            .accessibilityIdentifier("sound.play." + item.id.uuidString)
            .hoverEffect(.highlight)
            .help(playing ? soundText("Pause sound") : soundText("Play sound"))
            .draggable(transfer)
            HStack(spacing: 2) {
                if !narrow || type.isAccessibilitySize {
                    Button(action: favorite) {
                        Image(systemName: item.favorite ? "star.fill" : "star")
                            .foregroundStyle(item.favorite ? palette.lavender : Color.secondary)
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel(favoriteLabel)
                    .accessibilityIdentifier("sound.favorite." + item.id.uuidString)
                    .hoverEffect(.highlight)
                    .help(favoriteLabel)
                }
                if let insert, !narrow {
                    Button(action: insert) {
                        Image(systemName: "plus.circle").foregroundStyle(palette.mint)
                            .frame(width: 46, height: 46).contentShape(Rectangle())
                    }
                    .accessibilityLabel(soundText("Add to timeline"))
                    .accessibilityIdentifier("sound.insert." + item.id.uuidString)
                    .hoverEffect(.highlight)
                    .help(soundText("Add to timeline"))
                }
                Menu { actions } label: {
                    Image(systemName: "ellipsis").frame(width: 46, height: 46).contentShape(Rectangle())
                }
                .accessibilityLabel(soundText("Sound actions"))
                .accessibilityValue(item.title)
                .accessibilityIdentifier("sound.more." + item.id.uuidString)
                .help(soundText("Sound actions"))
            }
        }
        .buttonStyle(.borderless)
        .contextMenu { actions }
    }

    private var favoriteLabel: String {
        item.favorite ? soundText("Remove from favorites") : soundText("Mark as favorite")
    }

    @ViewBuilder private var actions: some View {
        if let insert {
            Button(soundText("Add to timeline"), systemImage: "plus.circle", action: insert)
                .accessibilityIdentifier("sound.menu.insert")
        }
        Button(soundText("Add to playlist"), systemImage: "music.note.list", action: playlist)
            .accessibilityIdentifier("sound.menu.playlist")
        Button(favoriteLabel, systemImage: item.favorite ? "star.slash" : "star", action: favorite)
            .accessibilityIdentifier("sound.menu.favorite")
        Button(tagText("Library name and tags"), systemImage: "tag", action: edit)
            .accessibilityIdentifier("sound.menu.edit")
        Button(tagText("File metadata"), systemImage: "info.circle", action: showDetails)
            .accessibilityIdentifier("sound.menu.details")
        Button(soundEditText("Edit audio and EQ"), systemImage: "waveform.path", action: process)
            .accessibilityIdentifier("sound.menu.process")
        Button(convertText("Convert or compress"), systemImage: "slider.horizontal.3", action: convert)
            .accessibilityIdentifier("sound.menu.convert")
        ShareLink(item: transfer, preview: SharePreview(Text(verbatim: item.title), icon: Image(systemName: "waveform"))) {
            Label(soundText("Share audio"), systemImage: "square.and.arrow.up")
        }
        .accessibilityIdentifier("sound.menu.share")
        Divider()
        Button(soundText("Remove from library"), systemImage: "trash", role: .destructive, action: remove)
            .accessibilityIdentifier("sound.menu.remove")
    }
}

@MainActor
struct SoundShelfEditor: View {
    let item: SoundShelf.Item
    let completed: (SoundShelf.Item) -> Void
    @Environment(\.soundShelfStore) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var terms: String
    @State private var favorite: Bool
    @State private var saving = false
    @State private var issue: String?

    init(item: SoundShelf.Item, completed: @escaping (SoundShelf.Item) -> Void) {
        self.item = item
        self.completed = completed
        _title = State(initialValue: item.title)
        _terms = State(initialValue: item.tags.joined(separator: ", "))
        _favorite = State(initialValue: item.favorite)
    }

    private var tags: [String] {
        terms.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : terms.components(separatedBy: ",")
    }

    private var validation: String? {
        do {
            _ = try SoundShelf.title(title)
            _ = try SoundShelf.tags(tags)
            return nil
        } catch { return soundIssue(error) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(soundText("Sound name"), text: $title)
                        .accessibilityIdentifier("sound.edit.name")
                    TextField(soundText("Tags, separated by commas"), text: $terms)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("sound.edit.tags")
                    Toggle(soundText("Favorite"), isOn: $favorite)
                        .accessibilityIdentifier("sound.edit.favorite")
                } footer: {
                    Text(soundText("Names and tags are only used in the library. The audio file keeps its original metadata."))
                }
                if let error = validation ?? issue {
                    Text(error).font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("sound.edit.error")
                }
                if saving { ProgressView(soundText("Checking the copy")) }
            }
            .disabled(saving)
            .navigationTitle(soundText("Edit name and tags")).navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(soundText("Cancel")) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(soundText("Save")) { saving = true }
                        .disabled(saving || validation != nil).accessibilityIdentifier("sound.edit.save")
                }
            }
        }
        .task(id: saving) {
            guard saving else { return }
            defer { saving = false }
            do {
                let fresh = try await store.update(item, title: title, tags: tags, favorite: favorite)
                guard !Task.isCancelled else { return }
                completed(fresh)
                dismiss()
            } catch { if !Task.isCancelled { issue = soundIssue(error) } }
        }
    }
}
