// SPDX-License-Identifier: MIT
import Foundation

/// Only commands the current workspace can perform. No hidden host actions.
public enum TimelineCommand: String, CaseIterable, Identifiable, Sendable {
    case playPause, pause, stepBack, stepForward, secondBack, secondForward
    case previousCut, nextCut, projectStart, projectEnd, clipStart, clipEnd
    case zoomOut, zoomIn, fit, focusClip, jog
    case markIn, markOut, markClip, clearRange, goIn, goOut, addMarker, previousMarker, nextMarker
    case toggleSnap, selectRange, selectTrack, toggleMulti, finishSelecting
    case find, timecode, clipList, help, review, extractAudio, soundLibrary, mediaDetails
    case layout, cycleTools, focusWorkspace, toggleNavigator
    public var id: String { rawValue }
}

public struct TimelineShortcut: Codable, Hashable, Sendable {
    public struct Modifiers: OptionSet, Codable, Hashable, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        public static let control = Self(rawValue: 1)
        public static let option = Self(rawValue: 2)
        public static let shift = Self(rawValue: 4)
        public static let command = Self(rawValue: 8)
    }

    public static let symbols = ["space", "left", "right", "up", "down"]
    public static let keys = Array("abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;,./'").map { String($0) } + symbols
    public let key: String
    public let modifiers: Modifiers

    public init(_ key: String, _ modifiers: Modifiers = []) throws {
        let value = key.lowercased()
        guard Self.keys.contains(value), (0...15).contains(modifiers.rawValue) else {
            throw TimelineKeyboard.Issue.unknownKey
        }
        // Keep OS navigation, app switching and system search available.
        if modifiers.contains(.command) && ["space", "h", "q", "w", "m", "l"].contains(value) {
            throw TimelineKeyboard.Issue.reserved
        }
        if modifiers.contains([.control, .option]) || (value == "space" && modifiers.contains(.control)) {
            throw TimelineKeyboard.Issue.reserved
        }
        self.key = value
        self.modifiers = modifiers
    }

    private enum CodingKeys: String, CodingKey { case key, modifiers }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(String.self, forKey: .key),
                      fields.decode(Modifiers.self, forKey: .modifiers))
    }

    public var label: String {
        var prefix = ""
        if modifiers.contains(.control) { prefix += "⌃" }
        if modifiers.contains(.option) { prefix += "⌥" }
        if modifiers.contains(.shift) { prefix += "⇧" }
        if modifiers.contains(.command) { prefix += "⌘" }
        let symbols = ["space": "Space", "left": "←", "right": "→", "up": "↑", "down": "↓"]
        return prefix + (symbols[key] ?? key.uppercased())
    }
}

/// Shortcuts belong to this installation, outside the media document. A
/// missing key in a valid settings file is an intentional unassignment.
public struct TimelineKeyboard: Equatable, Sendable {
    public enum Issue: Error, Equatable, Sendable {
        case unknownKey, reserved, conflict(TimelineCommand), invalidSettings
    }
    private struct Archive: Codable {
        let version: Int
        let keys: [String: TimelineShortcut]
    }
    private var keys: [TimelineCommand: TimelineShortcut] = [:]
    public subscript(_ action: TimelineCommand) -> TimelineShortcut? { keys[action] }

    public init() {
        let defaults: [(TimelineCommand, String, TimelineShortcut.Modifiers)] = [
            (.playPause, "space", []), (.pause, "k", []),
            (.stepBack, "left", []), (.stepForward, "right", []),
            (.secondBack, "left", .shift), (.secondForward, "right", .shift),
            (.previousCut, "up", []), (.nextCut, "down", []),
            (.projectStart, "left", .command), (.projectEnd, "right", .command),
            (.clipStart, "[", []), (.clipEnd, "]", []),
            (.zoomOut, "-", []), (.zoomIn, "=", []), (.fit, "\\", []),
            (.focusClip, "z", []), (.jog, "j", []),
            (.markIn, "i", []), (.markOut, "o", []), (.markClip, "x", []),
            (.clearRange, "x", .option), (.goIn, "i", .shift), (.goOut, "o", .shift),
            (.addMarker, "m", []), (.previousMarker, "m", [.option, .shift]), (.nextMarker, "m", .shift),
            (.toggleSnap, "s", []), (.selectRange, "r", []), (.selectTrack, "t", []),
            (.toggleMulti, "v", []), (.finishSelecting, "d", []),
            (.find, "f", .command), (.timecode, "g", []), (.clipList, "b", []), (.help, "/", .shift),
            (.review, "r", .shift), (.extractAudio, "e", .shift), (.soundLibrary, "l", []),
            (.mediaDetails, "d", .shift), (.layout, "u", .shift), (.cycleTools, "t", .shift),
            (.focusWorkspace, "h", .shift), (.toggleNavigator, "b", .shift)
        ]
        for (command, key, flags) in defaults { keys[command] = try? TimelineShortcut(key, flags) }
    }

    public func command(for shortcut: TimelineShortcut) -> TimelineCommand? {
        keys.first(where: { $0.value == shortcut })?.key
    }

    public mutating func set(_ shortcut: TimelineShortcut?, for command: TimelineCommand,
                             replace: Bool = false) throws {
        if let shortcut, let other = self.command(for: shortcut), other != command {
            guard replace else { throw Issue.conflict(other) }
            keys[other] = nil
        }
        keys[command] = shortcut
    }

    public func encoded() throws -> Data {
        let archive = Archive(version: 1, keys: Dictionary(uniqueKeysWithValues: keys.map { ($0.key.rawValue, $0.value) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(archive)
    }

    public init(saved data: Data) throws {
        guard !data.isEmpty, data.count <= 16_384 else { throw Issue.invalidSettings }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        guard archive.version == 1, archive.keys.count <= TimelineCommand.allCases.count else {
            throw Issue.invalidSettings
        }
        for (name, shortcut) in archive.keys {
            guard let command = TimelineCommand(rawValue: name) else { throw Issue.invalidSettings }
            try set(shortcut, for: command)
        }
    }
}
