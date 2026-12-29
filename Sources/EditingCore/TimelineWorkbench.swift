// SPDX-License-Identifier: MIT
import Foundation

/// A window may be resized or split while editing. Only presentation choices
/// belong here. No project ID, timeline position, media or shortcut overrides.
public struct TimelineWorkbench: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case edit, marks, audio, review, custom
    }

    public enum Item: Hashable, Sendable {
        case selection, waveform, command(TimelineCommand)
    }

    public static let maxPins = 8
    public static let defaults: [TimelineCommand] = [
        .addMarker, .toggleSnap, .markClip, .timecode, .soundLibrary, .focusClip
    ]
    public static var pinnable: [TimelineCommand] {
        TimelineCommand.allCases.filter {
            switch $0 {
            case .help, .layout, .cycleTools, .focusWorkspace, .toggleNavigator: return false
            default: return true
            }
        }
    }

    public var mode: Mode = .edit
    public var showOverview = true
    public var shortLanes = false
    public var preferNavigator = false
    public private(set) var pins = defaults

    public init() {}

    /// Small, versioned scene value. Ignore malformed or stale payloads
    /// as a whole. Never apply half of a saved toolbar.
    public init(restoring saved: String) {
        guard saved.utf8.count <= 512 else { return }
        let fields = saved.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 6, fields[0] == "1", let mode = Mode(rawValue: String(fields[1])),
              fields[2...4].allSatisfy({ $0 == "0" || $0 == "1" }) else { return }
        let ids = fields[5].split(separator: ",", omittingEmptySubsequences: false)
        guard (1...Self.maxPins).contains(ids.count) else { return }
        let commands = ids.compactMap { TimelineCommand(rawValue: String($0)) }
        guard commands.count == ids.count, Set(commands).count == ids.count,
              Set(commands).isSubset(of: Set(Self.pinnable)) else { return }
        self.mode = mode
        showOverview = fields[2] == "1"
        shortLanes = fields[3] == "1"
        preferNavigator = fields[4] == "1"
        pins = commands
    }

    public var saved: String {
        ["1", mode.rawValue, showOverview ? "1" : "0", shortLanes ? "1" : "0",
         preferNavigator ? "1" : "0", pins.map(\.rawValue).joined(separator: ",")].joined(separator: "|")
    }

    public mutating func cycle() {
        switch mode {
        case .edit: mode = .marks
        case .marks: mode = .audio
        case .audio: mode = .review
        case .review: mode = .custom
        case .custom: mode = .edit
        }
    }

    @discardableResult
    public mutating func togglePin(_ command: TimelineCommand) -> Bool {
        guard Self.pinnable.contains(command) else { return false }
        if let location = pins.firstIndex(of: command) {
            guard pins.count > 1 else { return false }
            pins.remove(at: location)
        } else {
            guard pins.count < Self.maxPins else { return false }
            pins.append(command)
        }
        mode = .custom
        return true
    }

    @discardableResult
    public mutating func move(_ command: TimelineCommand, earlier: Bool) -> Bool {
        guard let index = pins.firstIndex(of: command) else { return false }
        let target = index + (earlier ? -1 : 1)
        guard pins.indices.contains(target) else { return false }
        pins.swapAt(index, target)
        mode = .custom
        return true
    }

    public mutating func resetPins() {
        pins = Self.defaults
        mode = .custom
    }

    private static let common: [Item] = [
        .command(.clipList), .selection, .command(.zoomOut), .command(.fit),
        .command(.zoomIn), .command(.focusClip), .command(.previousCut),
        .command(.clipStart), .command(.clipEnd), .command(.nextCut),
        .command(.stepBack), .command(.stepForward), .waveform, .command(.find),
        .command(.review), .command(.mediaDetails), .command(.soundLibrary), .command(.timecode), .command(.jog)
    ]

    public var tools: [Item] {
        let priority: [Item]
        switch mode {
        case .edit: return Self.common
        case .marks:
            priority = [.selection, .command(.addMarker), .command(.markIn), .command(.markOut),
                        .command(.toggleSnap), .command(.markClip), .command(.previousMarker),
                        .command(.nextMarker), .command(.goIn), .command(.goOut), .command(.selectRange)]
        case .audio:
            priority = [.command(.soundLibrary), .waveform, .command(.extractAudio), .command(.jog),
                        .command(.focusClip), .command(.playPause), .command(.addMarker)]
        case .review:
            priority = [.command(.review), .command(.mediaDetails), .command(.find), .command(.clipList),
                        .command(.previousCut), .command(.nextCut), .command(.timecode),
                        .command(.stepBack), .command(.stepForward), .command(.addMarker)]
        case .custom:
            priority = pins.map(Item.command)
        }
        let first = Set(priority)
        return priority + Self.common.filter { !first.contains($0) }
    }

    public struct Layout: Equatable, Sendable {
        public let navigator: Double
        public let overview: Double
        public let expandedSwitcher: Bool
        public let showsProfileName: Bool

        /// Budget 46 pt each for commands and the layout switcher. Never put
        /// those two routes into the horizontally scrolling strip.
        public init(width: Double, settings: TimelineWorkbench, largeText: Bool, focus: Bool) {
            let outer = width.isFinite ? min(16_384, max(0, width)) : 0
            let minimum = largeText ? 920.0 : 740.0
            if !focus, settings.preferNavigator, outer >= minimum {
                navigator = largeText ? 356 : min(348, max(264, (outer * 0.30).rounded(.down)))
            } else { navigator = 0 }
            let strip = max(0, outer - (navigator > 0 ? navigator + 8 : 0))
            if !focus, settings.showOverview, strip >= (largeText ? 520 : 370) {
                overview = min(164, max(80, (strip * 0.17).rounded(.down)))
            } else { overview = 0 }
            expandedSwitcher = !focus && !largeText && strip >= 510
            showsProfileName = !focus && !largeText && strip >= 660
        }

        public var docked: Bool { navigator > 0 }
    }
}
