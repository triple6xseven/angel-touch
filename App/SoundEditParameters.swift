// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Compact controls for sample-accurate bounds. The typed editor is always
/// available, including when both handles share a pixel in the overview.
@MainActor
struct SoundEditBoundary: View {
    private typealias Point = SoundEditWindow.Point
    let point: SoundEditWindow.Point
    let plan: SoundConversionPlan
    @Binding var settings: SoundEditSettings
    let selected: Bool
    let activate: () -> Void
    let commit: () -> Void
    @State private var number = false
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type

    private var frame: Int64 { point.position(settings) }
    private var id: String { "soundEdit." + point.rawValue }
    private var limits: ClosedRange<Int64>? { point.limits(settings, frames: plan.frames) }

    var body: some View {
        let stack = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 4))
        stack {
            Button {
                activate()
                number = true
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(point.label).font(.subheadline.weight(.semibold))
                        Image(systemName: "pencil").font(.caption)
                    }
                    Text(soundEditFormat("%@ s", SoundRegion.seconds(frame, rate: plan.sampleRate)))
                        .font(.body.monospacedDigit())
                    Text(soundEditFormat("%lld sample frames", frame))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .foregroundStyle(selected ? palette.mint : Color.primary)
            .accessibilityIdentifier(id + ".value")
            HStack(spacing: 4) {
                step(-1)
                step(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $number) {
            if let limits {
                SoundEditNumber(point: point, rate: plan.sampleRate, range: limits, value: frame) { newFrame in
                    set(newFrame)
                }
            }
        }
    }

    private func step(_ delta: Int64) -> some View {
        let label = delta < 0 ? soundEditText("One sample earlier") : soundEditText("One sample later")
        return Button {
            activate()
            set(frame + delta)
        } label: {
            Image(systemName: delta < 0 ? "minus" : "plus")
                .frame(minWidth: 44, minHeight: 44)
                .background(palette.raised, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(limits?.contains(frame + delta) != true)
        .accessibilityLabel(point.label + " · " + label)
        .help(label)
        .accessibilityIdentifier(id + (delta < 0 ? ".minus" : ".plus"))
    }

    private func set(_ target: Int64) {
        guard let value = point.setting(target, in: settings, frames: plan.frames) else { return }
        settings = value
        commit()
    }
}

@MainActor
private struct SoundEditNumber: View {
    private enum Unit: String { case seconds, samples }

    let point: SoundEditWindow.Point
    let rate: Int
    let range: ClosedRange<Int64>
    let value: Int64
    let apply: (Int64) -> Void
    @State private var unit: Unit = .seconds
    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(point: SoundEditWindow.Point, rate: Int, range: ClosedRange<Int64>,
         value: Int64, apply: @escaping (Int64) -> Void) {
        self.point = point
        self.rate = rate
        self.range = range
        self.value = value
        self.apply = apply
        _text = State(initialValue: SoundRegion.seconds(value, rate: rate))
    }

    private func parse(_ raw: String, as mode: Unit) -> Int64? {
        switch mode {
        case .seconds: return try? SoundRegion.frame(seconds: raw, rate: rate)
        case .samples:
            let digits = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !digits.isEmpty, digits.utf8.count <= 18,
                  digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(digits)
        }
    }

    private func show(_ input: Int64) -> String {
        unit == .seconds ? SoundRegion.seconds(input, rate: rate) : String(input)
    }

    private var valid: Int64? {
        guard let entered = parse(text, as: unit), range.contains(entered) else { return nil }
        return entered
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker(soundEditText("Unit"), selection: $unit) {
                    Text(soundEditText("Seconds")).tag(Unit.seconds)
                    Text(soundEditText("Sample frames")).tag(Unit.samples)
                }.pickerStyle(.segmented)
                Section {
                    TextField(point.label, text: $text)
                        .keyboardType(unit == .seconds ? .decimalPad : .numberPad)
                        .font(.title2.monospacedDigit()).focused($focused)
                        .onSubmit { finish() }
                        .accessibilityIdentifier("soundEdit.number")
                    Button(soundEditText("Clear value")) { text = ""; focused = true }
                        .accessibilityIdentifier("soundEdit.number.clear")
                    if let valid {
                        Text(soundEditFormat("%@ s · %lld sample frames",
                                             SoundRegion.seconds(valid, rate: rate), valid))
                            .font(.callout.monospacedDigit()).accessibilityIdentifier("soundEdit.number.converted")
                    } else {
                        Text(soundEditText("Enter a value within these bounds."))
                            .foregroundStyle(.orange).accessibilityIdentifier("soundEdit.number.invalid")
                    }
                } footer: {
                    Text(verbatim: show(range.lowerBound) + " – " + show(range.upperBound))
                }
            }
            .navigationTitle(point.label).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(proText("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(proText("Done")) { finish() }.disabled(valid == nil)
                        .accessibilityIdentifier("soundEdit.number.done")
                }
            }
            .onChange(of: unit) { previous, _ in
                if let current = parse(text, as: previous) { text = show(current) }
                else { text = "" }
            }
            .onAppear { focused = true }
        }
    }

    private func finish() {
        guard let valid else { return }
        apply(valid)
        dismiss()
    }
}

@MainActor
struct SoundEditTone: View {
    let source: SoundConversionEngine.Recording
    @Binding var settings: SoundEditSettings
    let commit: () -> Void
    @Environment(\.editorPalette) private var palette

    private var bands: [Int] { SoundEqualizer.availableBands(at: source.plan.sampleRate) }
    private var shaped: Bool { settings.gainPercent != 100 || settings.levels.contains { $0 != 0 } }
    private var gain: String {
        let percent = settings.gainPercent
        guard percent > 0 else { return soundEditText("Muted") }
        return soundEditFormat("%lld%% · %+.2f dB", Int64(percent), 20 * log10(Double(percent) / 100))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            gainControl
            VStack(alignment: .leading, spacing: 8) {
                header
                ForEach(Array(SoundEqualizer.bands.enumerated()), id: \.offset) { index, hz in
                    let available = bands.contains(hz)
                    let label = soundEditFormat("%lld Hz", Int64(hz))
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(label).font(.callout.bold())
                            Spacer(minLength: 4)
                            Text(available ? soundEditFormat("%+lld dB", Int64(settings.levels[index])) :
                                    soundEditText("Unavailable at this rate"))
                                .monospacedDigit().foregroundStyle(available ? palette.mint : Color.secondary)
                                .accessibilityIdentifier("soundEdit.band.\(index).db")
                        }
                        if available {
                            let value = Binding(get: { Double(settings.levels[index]) }, set: {
                                settings.levels[index] = min(12, max(-12, Int($0.rounded())))
                            })
                            slider(value, limits: -12...12, label: label, id: "soundEdit.band.\(index)")
                        }
                    }
                }
            }
            .padding(14).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
            Toggle(soundEditText("Limit sample peaks to −1 dBFS"), isOn: Binding(
                get: { shaped || settings.limitPeaks }, set: { settings.limitPeaks = $0; commit() }))
                .disabled(shaped).accessibilityIdentifier("soundEdit.limit")
            Text(soundEditText("The limiter stays on while gain or EQ changes. A flat trim keeps the original peaks unless you enable it."))
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(soundEditText("Reset gain and EQ")) {
                settings.gainPercent = 100
                settings.limitPeaks = false
                apply([0, 0, 0, 0, 0])
            }.frame(minHeight: 44).accessibilityIdentifier("soundEdit.flat")
        }.tint(palette.mint)
    }

    private var header: some View {
        HStack {
            Text(soundEditText("Equalizer")).font(.headline)
            Spacer()
            Menu {
                Button(soundEditText("Flat")) { apply([0, 0, 0, 0, 0]) }
                Button(soundEditText("Clear speech")) { apply([-6, -2, 1, 3, 0]) }
                    .accessibilityIdentifier("soundEdit.preset.speech")
                Button(soundEditText("Warm")) { apply([3, 2, 0, -2, -1]) }
                Button(soundEditText("Less rumble")) { apply([-12, -4, 0, 0, 0]) }
                Button(soundEditText("Soft highs")) { apply([0, 0, 0, -2, -6]) }
            } label: {
                Label(soundEditText("Presets"), systemImage: "slider.horizontal.3").frame(minHeight: 44)
            }.accessibilityIdentifier("soundEdit.presets")
        }
    }

    private var gainControl: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(soundEditText("Digital gain")).font(.headline)
                Spacer(minLength: 4)
                Text(gain).monospacedDigit().foregroundStyle(palette.mint)
                    .accessibilityIdentifier("soundEdit.gain.value")
            }
            let value = Binding(get: { Double(settings.gainPercent) }, set: {
                settings.gainPercent = max(0, min(300, Int($0.rounded())))
            })
            slider(value, limits: 0...300, label: soundEditText("Digital gain"), id: "soundEdit.gain")
            HStack {
                ForEach([50, 100, 150, 200, 300], id: \.self) { percent in
                    Button {
                        settings.gainPercent = percent
                        commit()
                    } label: {
                        Text(verbatim: "\(percent)%").font(.caption.monospacedDigit().weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(percent == settings.gainPercent ? palette.ground : palette.mint)
                            .background(percent == settings.gainPercent ? palette.mint : palette.raised,
                                        in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain).accessibilityIdentifier("soundEdit.gain.\(percent)")
                }
            }
            Text(soundEditText("300% multiplies the signal by three before limiting. Your device volume stays the same."))
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if source.levels.peak * Double(settings.gainPercent) > 100 {
                Label(soundEditText("Gain alone would exceed 0 dBFS before limiting."), systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.orange).accessibilityIdentifier("soundEdit.overload")
            }
        }.padding(14).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private func slider(_ value: Binding<Double>, limits: ClosedRange<Double>, label: String, id: String) -> some View {
        Slider(value: value, in: limits, step: 1, onEditingChanged: { editing in if !editing { commit() } })
            .frame(minHeight: 44).accessibilityLabel(label)
            .accessibilityIdentifier(id)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: value.wrappedValue = min(limits.upperBound, value.wrappedValue + 1)
                case .decrement: value.wrappedValue = max(limits.lowerBound, value.wrappedValue - 1)
                @unknown default: return
                }
                commit()
            }
    }

    private func apply(_ values: [Int]) {
        settings.levels = SoundEqualizer.bands.enumerated().map { index, hz in bands.contains(hz) ? values[index] : 0 }
        commit()
    }
}
