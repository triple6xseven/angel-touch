// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// The host owns playback and performs the only seek after confirmation.
/// All jog, preset and offset changes stay local while the sheet is open.
@MainActor
struct TimelineTimecodeSheet: View {
    let current: Int64
    let duration: Int64
    let seek: (Int64) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focused: Bool
    @State private var text = ""
    @State private var unit = TimelineTimecode.Unit.timecode
    @State private var submitted = false

    private var target: Int64? {
        try? TimelineTimecode.resolve(text, unit: unit, current: current, duration: duration)
    }

    private var inputIssue: String? {
        do {
            _ = try TimelineTimecode.resolve(text, unit: unit, current: current, duration: duration)
            return nil
        } catch TimelineTimecode.Issue.incomplete {
            return nil
        } catch TimelineTimecode.Issue.outsideProject {
            return proText("Outside the timeline. Choose a position between zero and the end.")
        } catch TimelineTimecode.Issue.invalidClock {
            return proText("Use 00–59 for minutes and seconds, 00–29 for frames.")
        } catch {
            return unit == .seconds ? proText("Use a number with up to three decimal places.") : proText("Check the digits and separators.")
        }
    }

    private var layout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 6)) : AnyLayout(HStackLayout(spacing: 6))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    units
                    entry
                    feedback
                    positions
                    jog
                    hint
                }
                .padding()
                .frame(maxWidth: 600, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(palette.ground.ignoresSafeArea())
            .navigationTitle(proText("Go to time"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Cancel")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(proText("Go"), action: commit)
                        .disabled(target == nil || submitted)
                        .accessibilityIdentifier("timecode.go")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(proText("Hide keypad")) { focused = false }
                }
            }
        }
        .onAppear { focused = true }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private var units: some View {
        if typeSize.isAccessibilitySize {
            unitPicker.pickerStyle(.menu).frame(minHeight: 44)
        } else {
            unitPicker.pickerStyle(.segmented)
        }
    }

    private var unitPicker: some View {
        Picker(proText("Entry units"), selection: Binding(
            get: { unit },
            set: { next in
                guard unit != next else { return }
                unit = next
                text = ""
                focused = true
            }
        )) {
            Text(proText("Timecode")).tag(TimelineTimecode.Unit.timecode)
            Text(proText("Frames")).tag(TimelineTimecode.Unit.frames)
            Text(proText("Seconds")).tag(TimelineTimecode.Unit.seconds)
            Text(proText("Ticks")).tag(TimelineTimecode.Unit.ticks)
        }
        .accessibilityIdentifier("timecode.units")
    }

    private var entry: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                TextField(unit == .timecode ? "HH:MM:SS:FF" : "0", text: $text)
                    .font(.title2.monospaced())
                    .keyboardType(unit == .seconds ? .decimalPad : .asciiCapableNumberPad)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .focused($focused)
                    .submitLabel(.go)
                    .onSubmit(commit)
                    .frame(minHeight: 50)
                    .accessibilityLabel(proText("Time or offset"))
                    .accessibilityIdentifier("timecode.value")
                Button {
                    text = ""
                    focused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(proText("Clear time entry"))
                .disabled(text.isEmpty)
            }
            .padding(.leading, 14)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(focused ? palette.mint : palette.hairline)
            }
            layout {
                prefixButton("At", sign: "")
                prefixButton("− Earlier", sign: "-")
                prefixButton("+ Later", sign: "+")
            }
        }
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var sign: String {
        if trimmed.hasPrefix("+") { return "+" }
        return trimmed.hasPrefix("-") || trimmed.hasPrefix("−") ? "-" : ""
    }

    private func prefixButton(_ label: String, sign prefix: String) -> some View {
        let active = prefix == sign
        return Button {
            text = prefix + String(trimmed.dropFirst(sign.isEmpty ? 0 : 1))
            focused = true
        } label: {
            Text(proText(label)).font(.subheadline.weight(.medium))
                .foregroundStyle(active ? Color.black : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(active ? palette.mint : palette.raised, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var feedback: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let target {
                Label(readout(target), systemImage: "scope")
                    .font(.headline.monospacedDigit()).foregroundStyle(palette.mint)
                    .accessibilityIdentifier("timecode.target")
                Text(proFormat("%lld ticks · 600 Hz · 30 fps", target))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            } else if let inputIssue {
                Label(inputIssue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).accessibilityIdentifier("timecode.error")
            } else {
                Text(proText("Enter a position or use the controls below."))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
    }

    private var positions: some View {
        VStack(alignment: .leading, spacing: 4) {
            quickPosition("Playhead", current, key: "current")
            quickPosition("End", duration, key: "end")
        }
    }

    private func quickPosition(_ title: String, _ tick: Int64, key: String) -> some View {
        Button { setAddress(tick) } label: {
            layout {
                Text(proText(title))
                Spacer(minLength: 0)
                Text(readout(tick)).monospacedDigit()
                Image(systemName: "arrow.up.to.line")
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("timecode.insert." + key)
    }

    private var jog: some View {
        let value = target ?? current
        let previous = TimelineNavigationPlan.step(from: value, forward: false, duration: duration)
        let next = TimelineNavigationPlan.step(from: value, forward: true, duration: duration)
        return VStack(alignment: .leading, spacing: 8) {
            Text(proText("Jog destination")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            layout {
                jogButton("Previous frame", previous, disabled: previous == value, key: "previous")
                jogButton("Next frame", next, disabled: next == value, key: "next")
            }
            layout {
                jogButton("−1 tick", value > 0 ? value - 1 : 0, disabled: value <= 0, key: "backTick")
                jogButton("+1 tick", value < duration ? value + 1 : duration, disabled: value >= duration, key: "nextTick")
            }
        }
        .disabled(!text.isEmpty && target == nil)
    }

    private func jogButton(_ label: String, _ tick: Int64, disabled: Bool, key: String) -> some View {
        Button { setAddress(tick) } label: {
            Text(proText(label)).font(.subheadline).frame(maxWidth: .infinity, minHeight: 44)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityIdentifier("timecode.jog." + key)
    }

    private var hint: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch unit {
            case .timecode:
                Text(proText("On the 30 fps grid, enter HH:MM:SS:FF or compact digits. 13012 means 1 minute, 30 seconds, 12 frames."))
            case .frames:
                Text(proText("Count from frame 0 on the 30 fps composition grid. Each frame spans 20 ticks."))
            case .seconds:
                Text(proText("Use a decimal point or comma. Seconds round to the nearest 1/600 second."))
            case .ticks:
                Text(proText("600 ticks make one second. Tick entry keeps offsets between frame boundaries."))
            }
            Text(proText("Use + or − for offsets from the playhead. Jog changes the destination only. Press Return or Go to seek."))
        }
        .font(.footnote).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func readout(_ value: Int64) -> String {
        let remainder = value % TimelineNavigationPlan.stepTicks
        return TimelineTimecode.format(value) + (remainder == 0 ? "" : " + \(remainder)t")
    }

    private func setAddress(_ value: Int64) {
        guard (0...max(0, duration)).contains(value) else { return }
        if value % TimelineNavigationPlan.stepTicks == 0 {
            unit = .timecode
            text = TimelineTimecode.format(value)
        } else {
            unit = .ticks
            text = String(value)
        }
    }

    private func commit() {
        guard !submitted, let target else { return }
        submitted = true
        focused = false
        seek(target)
        dismiss()
    }
}
