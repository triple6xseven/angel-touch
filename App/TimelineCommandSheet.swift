// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Touch command palette and a hardware keyboard reference in one list.
/// The key cap opens the editor. The title performs the same command as a key.
struct TimelineCommandSheet: View {
    @ObservedObject var preferences: TimelineKeyPreferences
    let available: (TimelineCommand) -> Bool
    let run: (TimelineCommand) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @State private var query = ""
    @State private var editing: TimelineCommand?
    @State private var reset: TimelineKeyboard?
    @State private var recover = false
    @State private var failure = false

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        NavigationLink {
                            TimelineProfilesView(preferences: preferences)
                        } label: {
                            Label(proText("Keyboard profiles"), systemImage: "keyboard.badge.ellipsis")
                        }
                        .accessibilityIdentifier("timeline.profiles.open")
                        instructions
                        if let warning = preferences.warning {
                            Text(warning).foregroundStyle(.orange)
                                .accessibilityIdentifier("timeline.keyboard.warning")
                            Button(proText("Reload shortcut settings")) { preferences.reload() }
                            if preferences.canRecover {
                                Button(proText("Back up and restore defaults")) { recover = true }
                                    .accessibilityIdentifier("timeline.keyboard.recover")
                            }
                        }
                    }
                }
                ForEach(TimelineCommand.Category.allCases, id: \.self) { category in
                    let matches = TimelineCommand.allCases.filter { $0.category == category && matchesQuery($0) }
                    if !matches.isEmpty {
                        Section(proText(category.rawValue)) {
                            ForEach(matches) { command in row(command) }
                        }
                    }
                }
                if !query.isEmpty && !TimelineCommand.allCases.contains(where: matchesQuery) {
                    ContentUnavailableView.search(text: query)
                }
                Section {
                    Button(proText("Restore default shortcuts"), role: .destructive) { reset = preferences.layout }
                        .frame(minHeight: 44)
                        .disabled(!preferences.canSave)
                        .accessibilityIdentifier("timeline.keyboard.reset")
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(proText("Find a command or key")))
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(proText("Commands and shortcuts"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(proText("Done")) { dismiss() } }
            .sheet(item: $editing) { action in
                ShortcutEditor(action: action, preferences: preferences)
            }
            .confirmationDialog(proText("Restore all default shortcuts?"), isPresented: Binding(
                get: { reset != nil }, set: { if !$0 { reset = nil } }),
                titleVisibility: .visible, presenting: reset) { baseline in
                Button(proText("Restore defaults"), role: .destructive) {
                    do { try preferences.save(TimelineKeyboard(), replacing: baseline) } catch { failure = true }
                }
            }
            .alert(proText("Keep a backup and restore defaults?"), isPresented: $recover) {
                Button(proText("Back up and reset"), role: .destructive) {
                    do { try preferences.recoverDefaults() } catch { failure = true }
                }
                Button(proText("Cancel"), role: .cancel) {}
            } message: {
                Text(proText("A copy of the unreadable file stays on this device. Your saved profiles are unchanged."))
            }
            .alert(proText("Could not save shortcuts"), isPresented: $failure) {
                Button(proText("Reload shortcut settings")) { preferences.reload() }
                Button(proText("Cancel"), role: .cancel) {}
            }
        }
    }

    private var instructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(proText("Keyboard and pointer"), systemImage: "keyboard")
                .font(.headline)
            Text(proText("Tap a command to run it. Tap its key to change or remove the shortcut."))
            DisclosureGroup(proText("Keyboard, mouse and trackpad help")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(proText("Connect in system settings or use a wired device. Tap the keyboard on the timeline to focus it. Press Esc to release it."))
                    Text(proText("Use Jog for the wheel or a horizontal drag. Shift moves five frames. Command with the wheel changes zoom. Right-click a clip for actions."))
                    Text(proText("⌘ Command   ⇧ Shift   ⌥ Option   ⌃ Control"))
                    Text(proText("The grid is 30 fps. Markers and ranges belong to this session. Layout choices belong to this window. Shortcuts are shared across windows."))
                }
                .font(.footnote).foregroundStyle(.secondary)
                .padding(.vertical, 8)
            }
        }.font(.subheadline)
    }

    private func matchesQuery(_ action: TimelineCommand) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortcut = preferences.layout[action]
        return term.isEmpty || action.title.localizedCaseInsensitiveContains(term) ||
            action.rawValue.localizedCaseInsensitiveContains(term) ||
            shortcut?.key.localizedCaseInsensitiveContains(term) == true ||
            shortcut?.label.localizedCaseInsensitiveContains(term) == true
    }

    private func row(_ action: TimelineCommand) -> some View {
        HStack(spacing: 8) {
            Button { run(action) } label: {
                Text(action.title).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("timeline.perform." + action.rawValue)
            .disabled(!available(action) || action == .help)
            .foregroundStyle(available(action) && action != .help ? Color.primary : Color.secondary)
            Button { editing = action } label: {
                let key = preferences.layout[action]
                Text(key?.label ?? proText("Assign"))
                    .font(.subheadline.monospaced().weight(.medium))
                    .foregroundStyle(palette.mint)
                    .padding(.horizontal, 10)
                    .frame(minWidth: 68, minHeight: 36)
                    .background(palette.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.mint.opacity(0.30)) }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!preferences.canSave)
            .accessibilityLabel(proText("Change shortcut") + " · " + action.title)
            .accessibilityValue(preferences.layout[action]?.label ?? proText("Unassigned"))
            .accessibilityIdentifier("timeline.bind." + action.rawValue)
            .hoverEffect(.highlight)
        }
        .buttonStyle(.borderless)
    }
}

private struct ShortcutEditor: View {
    let action: TimelineCommand
    @ObservedObject var preferences: TimelineKeyPreferences
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @State private var key = ""
    @State private var modifiers = TimelineShortcut.Modifiers()
    @State private var recording = false
    @State private var error: String?
    @State private var baseline: TimelineKeyboard?
    @State private var conflict: Conflict?

    private struct Conflict {
        let shortcut: TimelineShortcut
        let owner: TimelineCommand
        let baseline: TimelineKeyboard
    }

    private var shortcut: TimelineShortcut? { try? TimelineShortcut(key, modifiers) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text(action.title)
                        Spacer()
                        Text(shortcut?.label ?? proText("Unassigned"))
                            .font(.title2.monospaced().weight(.semibold))
                            .foregroundStyle(palette.mint)
                            .accessibilityIdentifier("timeline.keyboard.chord")
                    }
                    Button {
                        error = nil
                        recording.toggle()
                    } label: {
                        Label(proText(recording ? "Press a shortcut now" : "Record from keyboard"),
                              systemImage: recording ? "record.circle.fill" : "keyboard")
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("timeline.keyboard.record")
                    .background {
                        if recording {
                            TimelineKeyInput(layout: preferences.layout, recording: true, onRecord: capture,
                                             lostFocus: { recording = false }).frame(width: 1, height: 1)
                        }
                    }
                    if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
                    if !key.isEmpty && shortcut == nil { Text(proText("This combination is reserved.")).foregroundStyle(.orange) }
                }
                Section(proText("Choose on screen")) {
                    Picker(proText("Key"), selection: $key) {
                        Text(proText("Unassigned")).tag("")
                        ForEach(TimelineShortcut.keys, id: \.self) { item in
                            Text((try? TimelineShortcut(item))?.label ?? item).tag(item)
                        }
                    }
                    .accessibilityIdentifier("timeline.keyboard.key")
                    modifier(.command, "⌘ Command", "command")
                    modifier(.shift, "⇧ Shift", "shift")
                    modifier(.option, "⌥ Option", "option")
                    modifier(.control, "⌃ Control", "control")
                }.disabled(recording)
                Section {
                    Button(proText("Use default for this command")) {
                        if let original = TimelineKeyboard()[action] {
                            key = original.key
                            modifiers = original.modifiers
                            error = nil
                        }
                    }
                    Button(proText("Remove shortcut"), role: .destructive) { save(nil) }
                        .disabled(preferences.layout[action] == nil)
                        .accessibilityIdentifier("timeline.keyboard.remove")
                }.disabled(recording)
            }
            .navigationTitle(proText("Change shortcut")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(proText("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(proText("Save")) { if let shortcut { save(shortcut) } }
                        .disabled(shortcut == nil || recording)
                        .accessibilityIdentifier("timeline.keyboard.save")
                }
            }
            .onAppear {
                guard baseline == nil else { return }
                baseline = preferences.layout
                if let current = preferences.layout[action] { key = current.key; modifiers = current.modifiers }
            }
            .confirmationDialog(proText("Shortcut already in use"),
                                isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } }),
                                titleVisibility: .visible, presenting: conflict) { pending in
                Button(proText("Reassign shortcut"), role: .destructive) {
                    save(pending.shortcut, confirmation: pending)
                }
                Button(proText("Cancel"), role: .cancel) {}
            } message: { other in
                Text(proText("This will remove the shortcut from") + " “" + other.owner.title + "”.")
            }
        }
    }

    private func modifier(_ flag: TimelineShortcut.Modifiers, _ label: String, _ name: String) -> some View {
        Toggle(proText(label), isOn: Binding(get: { modifiers.contains(flag) }, set: { enabled in
            if enabled { modifiers.insert(flag) } else { modifiers.remove(flag) }
            error = nil
        }))
        .frame(minHeight: 44)
        .accessibilityIdentifier("timeline.keyboard." + name)
    }

    private func capture(_ value: Result<TimelineShortcut, Error>) {
        recording = false
        switch value {
        case .success(let recorded):
            key = recorded.key
            modifiers = recorded.modifiers
        case .failure:
            error = proText("Choose a letter, digit, arrow, punctuation key or Space. Avoid system shortcuts.")
        }
    }

    private func save(_ shortcut: TimelineShortcut?, confirmation: Conflict? = nil) {
        do {
            guard let baseline, preferences.layout == baseline else { throw TimelineShortcutProfiles.Issue.stale }
            if let confirmation {
                guard confirmation.baseline == baseline, confirmation.shortcut == shortcut,
                      baseline.command(for: confirmation.shortcut) == confirmation.owner else {
                    throw TimelineShortcutProfiles.Issue.stale
                }
            }
            var next = baseline
            try next.set(shortcut, for: action, replace: confirmation != nil)
            try preferences.save(next, replacing: baseline)
            dismiss()
        } catch TimelineKeyboard.Issue.conflict(let other) {
            if let shortcut, let baseline { conflict = Conflict(shortcut: shortcut, owner: other, baseline: baseline) }
        } catch TimelineShortcutProfiles.Issue.stale {
            preferences.reload()
            self.error = proText("Shortcuts changed while you were editing. Reopen this command to review the new keys.")
        } catch {
            self.error = proText("Could not save shortcuts")
        }
    }
}
