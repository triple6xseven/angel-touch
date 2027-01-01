// SPDX-License-Identifier: MIT
import SwiftUI
import UIKit
import EditingCore

/// Scope hardware commands to the explicit timeline focus button or to one
/// key-recording sheet. A text field always receives its own keystrokes.
@MainActor
struct TimelineKeyInput: UIViewRepresentable {
    let layout: TimelineKeyboard
    let recording: Bool
    var onCommand: (TimelineCommand) -> Void = { _ in }
    var onRecord: (Result<TimelineShortcut, Error>) -> Void = { _ in }
    let lostFocus: () -> Void

    func makeUIView(context: Context) -> Receiver {
        let view = Receiver()
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true
        view.configuration = self
        return view
    }

    func updateUIView(_ uiView: Receiver, context: Context) {
        uiView.configuration = self
    }

    static func dismantleUIView(_ uiView: Receiver, coordinator: ()) {
        uiView.configuration = nil
        _ = uiView.resignFirstResponder()
    }

    final class Receiver: UIView {
        var configuration: TimelineKeyInput?
        override var canBecomeFirstResponder: Bool { configuration != nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // Defer until SwiftUI has installed the responder chain.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, let configuration = self.configuration else { return }
                if !self.becomeFirstResponder() { configuration.lostFocus() }
            }
        }

        override func resignFirstResponder() -> Bool {
            let wasActive = isFirstResponder
            let result = super.resignFirstResponder()
            if wasActive && result {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil, !self.isFirstResponder else { return }
                    self.configuration?.lostFocus()
                }
            }
            return result
        }

        private var eligible: Bool {
            guard isFirstResponder, window?.isKeyWindow == true, configuration != nil else { return false }
            // A modal composer may leave its underlying controller in the
            // hierarchy. Avoid consuming shortcuts through the presented sheet.
            guard var front = window?.rootViewController else { return false }
            while let next = front.presentedViewController, !next.isBeingDismissed { front = next }
            // A timeline itself may be hosted by a sheet. Only the frontmost
            // presentation containing this receiver can deliver or record input.
            return front.viewIfLoaded.map { self.isDescendant(of: $0) } ?? false
        }

        override var keyCommands: [UIKeyCommand]? {
            guard eligible, let configuration, !configuration.recording else { return nil }
            let commands = TimelineCommand.allCases.compactMap { action -> UIKeyCommand? in
                guard let shortcut = configuration.layout[action] else { return nil }
                let command = UIKeyCommand(input: shortcut.input, modifierFlags: shortcut.flags,
                                           action: #selector(performShortcut(_:)))
                command.discoverabilityTitle = action.title
                command.allowsAutomaticLocalization = false
                command.wantsPriorityOverSystemBehavior = TimelineShortcut.symbols.contains(shortcut.key)
                return command
            }
            let exit = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [],
                                    action: #selector(leaveTimeline))
            exit.discoverabilityTitle = proText("Release keyboard focus")
            exit.wantsPriorityOverSystemBehavior = true
            return commands + [exit]
        }

        @objc private func leaveTimeline() {
            // A cached command may arrive after focus moved to another view.
            // Release only this receiver and notify once, synchronously. Passive
            // changes still use the deferred callback in resignFirstResponder().
            guard eligible, let configuration, !configuration.recording,
                  super.resignFirstResponder() else { return }
            configuration.lostFocus()
        }

        @objc private func performShortcut(_ sender: UIKeyCommand) {
            guard eligible, let configuration, !configuration.recording else { return }
            for action in TimelineCommand.allCases {
                guard let shortcut = configuration.layout[action], shortcut.input == sender.input,
                      shortcut.flags == sender.modifierFlags else { continue }
                configuration.onCommand(action)
                return
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard eligible, let configuration,
                  let key = presses.compactMap(\.key).first(where: { !(224...231).contains($0.keyCode.rawValue) })
            else { super.pressesBegan(presses, with: event); return }
            if key.keyCode == .keyboardEscape {
                if configuration.recording {
                    _ = resignFirstResponder()
                } else if key.modifierFlags.intersection([.command, .alternate, .control, .shift]).isEmpty {
                    leaveTimeline()
                } else {
                    super.pressesBegan(presses, with: event)
                }
                return
            }
            let chord = Result { try TimelineShortcut(hardware: key) }
            if configuration.recording {
                configuration.onRecord(chord)
            } else if case .success(let shortcut) = chord, let action = configuration.layout.command(for: shortcut) {
                // UIKit forwards unmatched keys here. Use the same physical
                // positions for Cyrillic layouts and shifted punctuation.
                configuration.onCommand(action)
            } else {
                super.pressesBegan(presses, with: event)
            }
        }
    }
}

@MainActor
private extension TimelineShortcut {
    static let punctuation = [30: "1", 31: "2", 32: "3", 33: "4", 34: "5", 35: "6",
                              36: "7", 37: "8", 38: "9", 39: "0", 45: "-", 46: "=",
                              47: "[", 48: "]", 49: "\\", 51: ";", 52: "'", 54: ",", 55: ".", 56: "/"]
    static let special = ["left": UIKeyCommand.inputLeftArrow, "right": UIKeyCommand.inputRightArrow,
                          "up": UIKeyCommand.inputUpArrow, "down": UIKeyCommand.inputDownArrow, "space": " "]

    var input: String { Self.special[key] ?? key }

    var flags: UIKeyModifierFlags {
        var flags = UIKeyModifierFlags()
        if modifiers.contains(.shift) { flags.insert(.shift) }
        if modifiers.contains(.option) { flags.insert(.alternate) }
        if modifiers.contains(.command) { flags.insert(.command) }
        if modifiers.contains(.control) { flags.insert(.control) }
        return flags
    }

    init(hardware: UIKey) throws {
        let flags = hardware.modifierFlags
        var modifiers = Modifiers()
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.alternate) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        let plain = hardware.charactersIgnoringModifiers.lowercased()
        let input: String
        switch hardware.keyCode {
        case .keyboardLeftArrow: input = "left"
        case .keyboardRightArrow: input = "right"
        case .keyboardUpArrow: input = "up"
        case .keyboardDownArrow: input = "down"
        case .keyboardSpacebar: input = "space"
        default:
            if (4...29).contains(hardware.keyCode.rawValue) {
                if TimelineShortcut.keys.contains(plain), plain.first?.isLetter == true {
                    input = plain
                } else {
                    // Cyrillic and non-Latin layouts retain their physical positions.
                    input = TimelineShortcut.keys[Int(hardware.keyCode.rawValue) - 4]
                }
            } else if let physical = Self.punctuation[Int(hardware.keyCode.rawValue)] {
                input = physical
            } else if TimelineShortcut.keys.contains(plain) {
                input = plain
            } else { throw TimelineKeyboard.Issue.unknownKey }
        }
        try self.init(input, modifiers)
    }
}
