// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

extension TimelineWorkbench.Mode {
    var title: String {
        switch self {
        case .edit: proText("Editing")
        case .marks: proText("Markers")
        case .audio: proText("Audio")
        case .review: proText("Review")
        case .custom: proText("My tools")
        }
    }

    var symbol: String {
        switch self {
        case .edit: "slider.horizontal.3"
        case .marks: "flag.fill"
        case .audio: "waveform"
        case .review: "checklist"
        case .custom: "pin.fill"
        }
    }

    var summary: String {
        switch self {
        case .edit: proText("Navigate, zoom and step between cuts")
        case .marks: proText("Mark a range, snap and select")
        case .audio: proText("Find sounds, view waveforms and extract audio")
        case .review: proText("Check gaps, repeated shots and short clips")
        case .custom: proText("Put your most-used commands first")
        }
    }
}

extension TimelineCommand {
    var workbenchIcon: String {
        switch self {
        case .playPause: "playpause.fill"
        case .pause: "pause.fill"
        case .stepBack: "chevron.left"
        case .stepForward: "chevron.right"
        case .secondBack: "gobackward"
        case .secondForward: "goforward"
        case .previousCut: "backward.end.fill"
        case .nextCut: "forward.end.fill"
        case .projectStart: "backward.end.alt.fill"
        case .projectEnd: "forward.end.alt.fill"
        case .clipStart: "arrow.left.to.line"
        case .clipEnd: "arrow.right.to.line"
        case .zoomOut: "minus.magnifyingglass"
        case .zoomIn: "plus.magnifyingglass"
        case .fit: "arrow.down.right.and.arrow.up.left"
        case .focusClip: "scope"
        case .jog: "dial.medium"
        case .markIn: "arrow.right.to.line"
        case .markOut: "arrow.left.to.line"
        case .markClip: "rectangle.inset.filled"
        case .clearRange: "xmark.rectangle"
        case .goIn: "arrow.left.to.line"
        case .goOut: "arrow.right.to.line"
        case .addMarker: "plus.diamond"
        case .previousMarker: "chevron.backward.2"
        case .nextMarker: "chevron.forward.2"
        case .toggleSnap: "scope"
        case .selectRange: "rectangle.dashed"
        case .selectTrack: "rectangle.stack"
        case .toggleMulti: "checkmark.rectangle.stack"
        case .finishSelecting: "xmark.circle"
        case .find: "magnifyingglass"
        case .timecode: "timer"
        case .clipList: "list.bullet.rectangle"
        case .help: "command.square"
        case .review: "checklist"
        case .extractAudio: "waveform.badge.plus"
        case .soundLibrary: "music.note.list"
        case .mediaDetails: "info.circle"
        case .layout: "slider.horizontal.3"
        case .cycleTools: "arrow.triangle.2.circlepath"
        case .focusWorkspace: "arrow.up.left.and.arrow.down.right"
        case .toggleNavigator: "sidebar.right"
        }
    }

    var toolIdentifier: String {
        switch self {
        case .clipList: "list"
        case .focusClip: "focus"
        case .previousCut: "previous"
        case .nextCut: "next"
        case .clipStart: "start"
        case .clipEnd: "end"
        case .stepBack: "back"
        case .stepForward: "forward"
        case .jog: "dial"
        case .soundLibrary: "library"
        default: rawValue
        }
    }

    var toolLabel: String {
        switch self {
        case .clipStart: proText("Start of selected clip")
        case .clipEnd: proText("End of selected clip")
        case .stepBack: proText("Previous composition step, 1/30 second")
        case .stepForward: proText("Next composition step, 1/30 second")
        default: title
        }
    }
}

/// A stable entry at the trailing edge of the strip. Its width depends on
/// the actual workspace, including any pinned navigator, never screen bounds.
@MainActor
struct TimelineWorkbenchButton: View {
    let settings: TimelineWorkbench
    let layout: TimelineWorkbench.Layout
    let selectionCount: Int
    let hasRange: Bool
    let open: () -> Void
    let change: (TimelineWorkbench.Mode) -> Void
    let perform: (TimelineCommand) -> Void

    @Environment(\.editorPalette) private var palette
    private var mode: TimelineWorkbench.Mode { settings.mode }

    private var details: String {
        var labels = [mode.title]
        if selectionCount > 0 { labels.append(proFormat("Selected clips %lld", Int64(selectionCount))) }
        if hasRange { labels.append(proText("Range marked")) }
        if layout.docked { labels.append(proText("Clip navigator pinned")) }
        return labels.joined(separator: " · ")
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: mode.symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .overlay(alignment: .topTrailing) {
                        if !layout.expandedSwitcher && (selectionCount > 0 || hasRange) {
                            Circle().fill(palette.mint).frame(width: 7, height: 7).offset(x: 4, y: -3)
                        }
                    }
                if layout.expandedSwitcher {
                    if selectionCount > 0 {
                        Text(verbatim: String(selectionCount)).monospacedDigit()
                    } else if layout.showsProfileName {
                        Text(mode.title)
                    } else if hasRange {
                        Text(verbatim: "I–O")
                    }
                    Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(palette.mint)
            .lineLimit(1).minimumScaleFactor(0.75)
            .frame(width: layout.showsProfileName ? 110 : layout.expandedSwitcher ? 68 : 40, height: 36)
            .background(palette.mint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            .frame(minWidth: 46, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(proText("Timeline layout"))
        .accessibilityValue(details)
        .accessibilityIdentifier("timeline.layout")
        .help(proText("Timeline layout") + " · " + details)
        .contextMenu {
            ForEach(TimelineWorkbench.Mode.allCases, id: \.self) { value in
                Button { change(value) } label: {
                    Label(value.title, systemImage: mode == value ? "checkmark" : value.symbol)
                }
                .accessibilityIdentifier("layout.quick." + value.rawValue)
            }
            Divider()
            Button(TimelineCommand.toggleNavigator.title, systemImage: "sidebar.right") { perform(.toggleNavigator) }
            Button(proText("Hide tools"), systemImage: "eye.slash") { perform(.focusWorkspace) }
        }
    }
}

/// A reversible draft. Swiping the sheet away leaves the active layout alone.
@MainActor
struct TimelineWorkbenchSheet: View {
    private typealias Desk = TimelineWorkbench
    let keyboard: TimelineKeyboard
    let canDock: Bool
    let compact: Bool
    let commit: (TimelineWorkbench, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @State private var draft: TimelineWorkbench

    init(settings: TimelineWorkbench, keyboard: TimelineKeyboard, canDock: Bool, compact: Bool,
         commit: @escaping (TimelineWorkbench, Bool) -> Void) {
        self.keyboard = keyboard
        self.canDock = canDock
        self.compact = compact
        self.commit = commit
        _draft = State(initialValue: settings)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Desk.Mode.allCases, id: \.self) { mode in
                        modeButton(mode)
                    }
                    NavigationLink {
                        TimelinePinsEditor(settings: $draft, keyboard: keyboard)
                    } label: {
                        Label(proText("Choose and order tools"), systemImage: "pin").frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("layout.customize")
                } header: {
                    Text(proText("Tool set"))
                } footer: {
                    Text(proText("Switch the first tools in the strip. All other controls remain available."))
                }
                Section {
                    Toggle(isOn: $draft.preferNavigator) {
                        Label(proText("Pin clips and gaps"), systemImage: "sidebar.right").frame(minHeight: 44)
                    }.accessibilityIdentifier("layout.pinNavigator")
                    Toggle(isOn: $draft.showOverview) {
                        Label(proText("Timeline overview"), systemImage: "rectangle.split.3x1").frame(minHeight: 44)
                    }.accessibilityIdentifier("layout.overview")
                    if !compact {
                        Toggle(isOn: $draft.shortLanes) {
                            Label(proText("Compact tracks"), systemImage: "rectangle.compress.vertical").frame(minHeight: 44)
                        }.accessibilityIdentifier("layout.compact")
                    }
                } header: {
                    Text(proText("This window"))
                } footer: {
                    Text(canDock ? proText("The navigator stays beside the timeline while you select clips.")
                                 : proText("The navigator will return beside the timeline when the window is wide enough."))
                }
                Section {
                    Button { commit(draft, true) } label: {
                        Label(proText("Hide tools"), systemImage: "eye.slash").frame(minHeight: 44)
                    }.accessibilityIdentifier("layout.hide")
                } footer: {
                    Text(proText("Tap the button at the left of the ruler to bring the tools back."))
                }
            }
            .scrollContentBackground(.hidden).background(palette.ground).tint(palette.mint)
            .navigationTitle(proText("Timeline layout")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Cancel")) { dismiss() }.accessibilityIdentifier("layout.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(proText("Done")) { commit(draft, false) }.accessibilityIdentifier("layout.done")
                }
            }
        }
        .presentationDetents([.large])
    }

    private func modeButton(_ mode: Desk.Mode) -> some View {
        let active = mode == draft.mode
        return Button {
            draft.mode = mode
        } label: {
            HStack(spacing: 12) {
                Image(systemName: mode.symbol)
                    .font(.body.weight(.medium)).frame(width: 36, height: 36)
                    .background((active ? palette.mint : palette.lavender).opacity(0.13),
                                in: RoundedRectangle(cornerRadius: 10))
                    .foregroundStyle(active ? palette.mint : palette.lavender)
                VStack(alignment: .leading, spacing: 3) {
                    Text(mode.title).font(.subheadline.weight(.semibold))
                    Text(mode.summary).font(.footnote).foregroundStyle(.secondary)
                }.multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? palette.mint : Color.secondary)
            }
            .frame(minHeight: 46).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("layout.mode." + mode.rawValue)
    }
}

@MainActor
private struct TimelinePinsEditor: View {
    @Binding var settings: TimelineWorkbench
    let keyboard: TimelineKeyboard
    @State private var query = ""
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type

    private var filtered: [TimelineCommand] {
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return TimelineWorkbench.pinnable.filter { command in
            !settings.pins.contains(command) && (phrase.isEmpty || command.title.localizedCaseInsensitiveContains(phrase)
                || keyboard[command]?.label.localizedCaseInsensitiveContains(phrase) == true)
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(settings.pins) { command in pin(command) }
                Button(proText("Restore suggested tools")) { settings.resetPins() }
                    .frame(minHeight: 44).accessibilityIdentifier("layout.resetPins")
            } header: {
                Text(proFormat("Pinned %lld of %lld", Int64(settings.pins.count), Int64(TimelineWorkbench.maxPins)))
            } footer: {
                Text(proText("Keep at least one tool. Reordering or pinning switches to My tools."))
            }
            Section(proText("Available commands")) {
                ForEach(filtered) { command in
                    Button { settings.togglePin(command) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "plus.circle").foregroundStyle(palette.mint)
                            description(command)
                        }.frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(settings.pins.count >= TimelineWorkbench.maxPins)
                    .accessibilityIdentifier("layout.pin." + command.rawValue)
                }
            }
        }
        .scrollContentBackground(.hidden).background(palette.ground)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: proText("Command or shortcut"))
        .navigationTitle(proText("My tools")).navigationBarTitleDisplayMode(.inline)
    }

    private func description(_ command: TimelineCommand) -> some View {
        HStack(spacing: 8) {
            Image(systemName: command.workbenchIcon).foregroundStyle(palette.lavender)
                .frame(width: 22)
            Text(command.title).multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if let key = keyboard[command], !type.isAccessibilitySize {
                Text(verbatim: key.label).font(.caption.monospaced().weight(.medium))
                    .foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false)
            }
        }.font(.subheadline)
    }

    private func pin(_ command: TimelineCommand) -> some View {
        let layout = type.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            description(command)
            HStack(spacing: 0) {
                control("arrow.up", "Move earlier", "earlier", command) { settings.move(command, earlier: true) }
                    .disabled(command == settings.pins.first)
                control("arrow.down", "Move later", "later", command) { settings.move(command, earlier: false) }
                    .disabled(command == settings.pins.last)
                control("minus.circle", "Unpin tool", "unpin", command) { settings.togglePin(command) }
                    .disabled(settings.pins.count == 1)
            }
        }
    }

    private func control(_ symbol: String, _ key: String, _ id: String,
                         _ command: TimelineCommand, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(proText(key) + " · " + command.title)
        .accessibilityIdentifier("layout." + id + "." + command.rawValue)
        .help(proText(key))
    }
}
