// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Numeric editing is a preview inside the mix draft. The editor's single
/// Apply action remains the only place that commits to project history.
struct WaveformMixNumberSheet: View {
    enum Target: String, Identifiable {
        case gain, fadeIn, fadeOut
        var id: String { rawValue }
        var side: WaveformFadePlan.Side? {
            switch self {
            case .gain: nil
            case .fadeIn: .fadeIn
            case .fadeOut: .fadeOut
            }
        }
    }

    private typealias Unit = WaveformMixInput.Unit
    let target: Target
    let plan: WaveformFadePlan
    let accept: (WaveformFadePlan) -> Void
    @Environment(\.locale) private var locale
    @Environment(\.editorPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool
    @State private var text = ""
    @State private var alternate = false
    @State private var applied = false

    private var words: AudioMixText { AudioMixText(locale: locale) }
    private var title: String {
        if let side = target.side { return words.title(side) }
        return words("Base volume", "Громкость")
    }
    private var unit: Unit {
        if target == .gain { return alternate ? .decibels : .percent }
        return alternate ? .seconds : .ticks
    }
    private var proposal: WaveformFadePlan? {
        var next = plan
        if let side = target.side {
            guard let ticks = WaveformMixInput.sourceTicks(text, unit: unit, maximum: plan.maximum(side)) else { return nil }
            next.setLength(ticks, for: side)
        } else {
            guard let value = WaveformMixInput.gainPercent(text, unit: unit) else { return nil }
            next.setGain(value)
        }
        return next
    }

    /// The parser rejects even a fraction of a tick over the limit. Truncate
    /// the textual bound to six places without converting the whole clock to Double.
    private func seconds(_ ticks: Int64) -> String {
        let scale = Int64(Project.timescale)
        let fraction = (ticks % scale) * 1_000_000 / scale
        var digits = String(format: "%06lld", fraction)
        while digits.last == "0" { digits.removeLast() }
        return String(ticks / scale) + (digits.isEmpty ? "" : (locale.decimalSeparator ?? ".") + digits)
    }

    private var limits: String {
        if let side = target.side {
            let maximum = plan.maximum(side)
            if unit == .ticks {
                return words("0–\(maximum) whole source ticks · 600 ticks per second",
                             "0–\(maximum) целых тиков исходника · 600 тиков в секунде")
            }
            return words("0–\(seconds(maximum)) s · up to six decimal places",
                         "0–\(seconds(maximum)) с · до шести знаков после запятой")
        }
        if unit == .percent {
            return words("0–100% · whole numbers. Use 0 to mute.", "0–100% · целые числа. Введите 0, чтобы выключить звук.")
        }
        return words("−40 to 0 dB · up to two decimal places. The mix stores the nearest whole percent.",
                     "От −40 до 0 дБ · до двух знаков после запятой. В микшере сохранится ближайший целый процент.")
    }

    private func summary(_ value: WaveformFadePlan) -> String {
        if let side = target.side { return words.duration(value.length(side)) }
        return words.volume(value)
    }

    private var canAccept: Bool { !applied && proposal.map { $0.draft != plan.draft } == true }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(words("Unit", "Единица"), selection: $alternate) {
                        if target == .gain {
                            Text("%").tag(false)
                            Text(words("dB", "дБ")).tag(true)
                        } else {
                            Text(words("Ticks", "Тики")).tag(false)
                            Text(words("Seconds", "Секунды")).tag(true)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("audio.number.unit")
                    .onChange(of: alternate) { _, _ in text = ""; typing = true }
                    TextField(words("Enter a value", "Введите значение"), text: $text)
                        .font(.title2.monospacedDigit())
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.done).focused($typing)
                        .onSubmit(commit)
                        .frame(minHeight: 44)
                        .accessibilityLabel(title)
                        .accessibilityIdentifier("audio.number.input")
                } footer: {
                    Text(limits)
                        .foregroundStyle(!text.isEmpty && proposal == nil ? Color.orange : Color.secondary)
                        .accessibilityIdentifier("audio.number.limits")
                }

                Section(words("Current draft", "Сейчас в микшере")) {
                    Text(summary(plan)).monospacedDigit()
                }
                if let proposal {
                    Section(words("Value to use", "После изменения")) {
                        Text(summary(proposal))
                            .font(.title3.monospacedDigit().weight(.medium))
                            .foregroundStyle(palette.mint)
                            .accessibilityIdentifier("audio.number.preview")
                        if let side = target.side, !plan.map.isUnitSpeed {
                            Text(words("Playback · ", "На таймлайне · ") + words.time(proposal.timelineTicks(side)))
                                .font(.footnote.monospacedDigit())
                        }
                    }
                } else if !text.isEmpty {
                    Text(words("Check the value and unit.", "Проверьте значение и единицу измерения."))
                        .foregroundStyle(.orange).accessibilityIdentifier("audio.number.invalid")
                }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("audio.number.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(words("Use value", "Готово"), action: commit).disabled(!canAccept)
                        .accessibilityIdentifier("audio.number.use")
                }
            }
            .onAppear { typing = true }
        }
    }

    private func commit() {
        guard canAccept, let proposal else { return }
        applied = true
        accept(proposal)
        dismiss()
    }
}
