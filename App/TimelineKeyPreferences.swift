// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

func proText(_ value: String) -> String {
    NSLocalizedString(value, tableName: "CreatorTools", comment: "")
}

func proFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: proText(key), locale: Locale.current, arguments: arguments)
}

extension TimelineCommand {
    var title: String {
        switch self {
        case .playPause: proText("Play or pause")
        case .pause: proText("Pause playback")
        case .stepBack: proText("Previous frame on grid")
        case .stepForward: proText("Next frame on grid")
        case .secondBack: proText("Back one second")
        case .secondForward: proText("Forward one second")
        case .previousCut: proText("Previous cut")
        case .nextCut: proText("Next cut")
        case .projectStart: proText("Beginning of timeline")
        case .projectEnd: proText("End of timeline")
        case .clipStart: proText("Start of selection")
        case .clipEnd: proText("End of selection")
        case .zoomOut: proText("Zoom out")
        case .zoomIn: proText("Zoom in")
        case .fit: proText("Fit timeline")
        case .focusClip: proText("Fit selected clip")
        case .jog: proText("Show or hide jog wheel")
        case .markIn: proText("Set IN")
        case .markOut: proText("Set OUT")
        case .markClip: proText("Mark selected clip")
        case .clearRange: proText("Clear range")
        case .goIn: proText("Go to IN")
        case .goOut: proText("Go to OUT")
        case .addMarker: proText("Add marker")
        case .previousMarker: proText("Previous marker")
        case .nextMarker: proText("Next marker")
        case .toggleSnap: proText("Toggle snap")
        case .selectRange: proText("Select clips in range")
        case .selectTrack: proText("Select current track")
        case .toggleMulti: proText("Toggle multi-selection")
        case .finishSelecting: proText("Clear selection")
        case .find: proText("Find in timeline")
        case .timecode: proText("Go to timecode")
        case .clipList: proText("Clips and gaps")
        case .help: proText("Commands and shortcuts")
        case .review: proText("Review timeline")
        case .extractAudio: proText("Extract original audio")
        case .soundLibrary: proText("Sound library")
        case .mediaDetails: tagText("Media details and tags")
        case .layout: proText("Timeline layout")
        case .cycleTools: proText("Next tool set")
        case .focusWorkspace: proText("Hide or restore tools")
        case .toggleNavigator: proText("Toggle clip navigator")
        }
    }

    var category: Category {
        switch self {
        case .playPause, .pause, .stepBack, .stepForward, .secondBack, .secondForward: .transport
        case .previousCut, .nextCut, .projectStart, .projectEnd, .clipStart, .clipEnd: .navigation
        case .zoomOut, .zoomIn, .fit, .focusClip, .jog, .layout, .cycleTools, .focusWorkspace, .toggleNavigator: .display
        case .markIn, .markOut, .markClip, .clearRange, .goIn, .goOut, .addMarker, .previousMarker, .nextMarker: .marks
        case .toggleSnap, .selectRange, .selectTrack, .toggleMulti, .finishSelecting: .selection
        case .find, .timecode, .clipList, .help, .review, .extractAudio, .soundLibrary, .mediaDetails: .tools
        }
    }

    enum Category: String, CaseIterable {
        case tools = "Tools"
        case transport = "Playback"
        case navigation = "Navigation"
        case display = "Viewport"
        case marks = "Markers and range"
        case selection = "Selection"
    }
}

/// A tiny local preferences file shared across rotated layouts. Failed saves
/// preserve the last working map. No project or media identity is stored.
@MainActor
final class TimelineKeyPreferences: ObservableObject {
    static let shared = TimelineKeyPreferences()
    @Published private var keys: TimelineShortcutProfiles.ActiveKeys?
    @Published private(set) var profiles = TimelineShortcutProfiles()
    @Published private(set) var profilesUnavailable = false
    private let profileFile: URL?
    private let file: URL?

    var layout: TimelineKeyboard { keys?.layout ?? TimelineKeyboard() }
    var canRecover: Bool { keys?.needsRecovery == true }
    var canSave: Bool { keys?.needsRecovery == false }
    var warning: String? {
        canSave ? nil : proText("Shortcut settings could not be read. Defaults are active.")
    }

    init(directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first) {
        file = directory?.appendingPathComponent("TimelineKeys-v1.json")
        profileFile = directory?.appendingPathComponent("TimelineProfiles-v1.json")
        reload()
    }

    func reload() {
        keys = file.flatMap { try? TimelineShortcutProfiles.ActiveKeys(file: $0) }
        if let profileFile, let library = try? TimelineShortcutProfiles.load(from: profileFile) {
            profiles = library
            profilesUnavailable = false
        } else { profilesUnavailable = true }
    }

    func save(_ value: TimelineKeyboard, replacing baseline: TimelineKeyboard) throws {
        guard let keys, keys.layout == baseline else { throw TimelineShortcutProfiles.Issue.stale }
        self.keys = try keys.saving(value)
    }

    func recoverDefaults() throws {
        guard let keys, keys.needsRecovery else { throw TimelineShortcutProfiles.Issue.stale }
        self.keys = try keys.recoverDefaults()
    }

    private func update(_ body: (inout TimelineShortcutProfiles) throws -> Void) throws {
        guard !profilesUnavailable, let profileFile else { throw TimelineKeyboard.Issue.invalidSettings }
        try FileManager.default.createDirectory(at: profileFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        var next = profiles
        try body(&next)
        try next.write(to: profileFile, replacing: profiles)
        profiles = next
    }

    func add(_ profile: TimelineShortcutProfiles.Profile) throws { try update { try $0.add(profile) } }
    func remove(_ profile: TimelineShortcutProfiles.Profile) throws { try update { try $0.remove(profile) } }

    /// The preview describes a particular active mapping. Never silently replace a newer one.
    func activate(_ proposed: TimelineKeyboard, replacing baseline: TimelineKeyboard) throws {
        guard !profilesUnavailable, let profileFile, canSave, let keys, keys.layout == baseline else {
            throw TimelineShortcutProfiles.Issue.stale
        }
        try FileManager.default.createDirectory(at: profileFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        var next = profiles
        var committed = keys
        try next.install(proposed, replacing: baseline, at: profileFile) { committed = try keys.saving($0) }
        self.keys = committed
        profiles = next
    }
}
