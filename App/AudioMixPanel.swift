// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

struct AudioMixRequest: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

struct AudioMixPanel: View {
    private typealias Side = WaveformFadePlan.Side
    @Environment(\.editorPalette) private var palette
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss
    let request: AudioMixRequest
    let apply: (Int, Int64, Int64) -> Void
    @State private var plan: WaveformFadePlan?
    @State private var lastAudibleGain: Int
    @State private var edited = false
    @State private var fineStep = false
    @State private var applied = false
    @State private var extracting = false
    @State private var mixFile: ClipMixFile?
    @State private var numeric: WaveformMixNumberSheet.Target?

    init(request: AudioMixRequest, apply: @escaping (Int, Int64, Int64) -> Void) {
        self.request = request
        self.apply = apply
        let initial = WaveformFadePlan(clip: request.clip).flatMap { candidate in
            request.asset.id == request.clip.assetID && request.asset.kind != .image
                && candidate.map.sourceEnd <= request.asset.durationTicks ? candidate : nil
        }
        _plan = State(initialValue: initial)
        let gain = initial?.draft.gainPercent ?? 100
        _lastAudibleGain = State(initialValue: gain > 0 ? gain : 100)
    }

    private var words: AudioMixText { AudioMixText(locale: locale) }
    private var step: Int64 { fineStep ? 1 : Int64(Project.timescale) / 10 }
    private var canApply: Bool { !applied && edited && plan?.hasChanges == true }

    private func edit(_ change: (inout WaveformFadePlan) -> Void) {
        guard var value = plan, !applied else { return }
        let previous = value.draft
        change(&value)
        guard previous != value.draft else { return }
        plan = value
        edited = true
        if value.draft.gainPercent > 0 { lastAudibleGain = value.draft.gainPercent }
    }

    private func resetUnity() {
        edit {
            $0.setGain(100)
            $0.setLength(0, for: .fadeIn)
            $0.setLength(0, for: .fadeOut)
        }
        // Explicit reanchoring is also valid when the trimmed portion is flat.
        edited = true
    }

    private func commit() {
        guard canApply, let draft = plan?.draft else { return }
        applied = true
        apply(draft.gainPercent, draft.fadeInTicks, draft.fadeOutTicks)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label(request.asset.filename, systemImage: request.asset.kind == .audio ? "waveform" : "film")
                        .font(.headline.weight(.semibold)).lineLimit(2)
                    if request.asset.kind == .video, request.asset.id == request.clip.assetID {
                        Button { extracting = true } label: {
                            Label(proText("Extract original audio"), systemImage: "waveform.badge.plus")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("audio.mix.extract")
                    }
                    if let plan {
                        Button {
                            let draft = plan.draft
                            mixFile = ClipMixFile(asset: request.asset, clip: request.clip, gainPercent: draft.gainPercent,
                                                  fadeIn: draft.fadeInTicks, fadeOut: draft.fadeOutTicks, changed: canApply)
                        } label: {
                            Label(soundText("Export clip audio"), systemImage: "waveform.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("audio.mix.export")
                        WaveformFadeEditor(asset: request.asset, clip: request.clip, plan: plan,
                                           onDrag: { side, position in edit { $0.drag(side, to: position) } },
                                           onStep: { side, delta in edit { $0.adjust(side, by: delta) } })
                        if plan.inherited { inheritedControls }
                        volumeControl(plan)
                        fadesControl(plan)
                        Button("Reset to unity · 100%, no fades") { resetUnity() }
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .buttonStyle(.bordered)
                            .disabled(!plan.inherited && plan.draft.gainPercent == 100
                                      && plan.draft.fadeInTicks == 0 && plan.draft.fadeOutTicks == 0)
                            .accessibilityIdentifier("audio.mix.reset")
                        Text("Volume and fades apply to this clip’s audio, if present.")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(words("Tap Apply to hear the mix in playback and use it in exports.",
                                   "Нажмите «Применить», чтобы услышать изменения при просмотре и включить их в экспорт."))
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("The proposed gain envelope is invalid. No changes can be applied.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(16).frame(maxWidth: 680).frame(maxWidth: .infinity)
            }
            .background(palette.ground)
            .navigationTitle("Audio mix").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.accessibilityIdentifier("audio.mix.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { commit() }.disabled(!canApply)
                        .accessibilityIdentifier("audio.mix.apply")
                }
            }
        }
        .presentationDetents([.large])
        .sheet(item: $mixFile) { clip in AudioFileSheet(asset: clip.asset, mix: clip).id(clip.id) }
        .sheet(isPresented: $extracting) { AudioFileSheet(asset: request.asset).id(request.asset.id) }
        .sheet(item: $numeric) { target in
            if let plan {
                WaveformMixNumberSheet(target: target, plan: plan) { proposal in
                    guard self.plan == plan else { return }
                    edit { $0 = proposal }
                }
            }
        }
    }

    private var inheritedControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("This clip preserves a gain envelope anchored to a different source interval. The draft uses any remaining ramp spans as starting values. Applying a mix here reanchors fades to the selected clip's own boundaries. Cancel keeps the current envelope.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary)
            Button("Use clip-relative fades") { edited = true }
                .font(.caption.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                .buttonStyle(.bordered).disabled(edited)
                .accessibilityIdentifier("audio.mix.reanchor")
        }
    }

    private func numericButton(_ target: WaveformMixNumberSheet.Target) -> some View {
        let title = target.side.map { words.title($0) } ?? words("Base volume", "Громкость")
        return Button { numeric = target } label: {
            Image(systemName: "number.square")
                .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel(words("Enter a value", "Ввести значение") + " · " + title)
        .accessibilityIdentifier("audio.mix." + target.rawValue + ".number")
        .help(words("Enter a precise value", "Указать точное значение"))
    }

    private func volumeControl(_ value: WaveformFadePlan) -> some View {
        let gain = value.draft.gainPercent
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                 : AnyLayout(HStackLayout(spacing: 10))
        return VStack(alignment: .leading, spacing: 6) {
            layout {
                HStack(spacing: 0) {
                    Text("Base volume").font(.headline)
                    numericButton(.gain)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                Text(words.volume(value))
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.mint)
                    .accessibilityIdentifier("audio.mix.level")
            }
            layout {
                AdjustmentRuler(value: Binding(get: { Double(gain) }, set: { newGain in
                    guard newGain.isFinite else { return }
                    edit { $0.setGain(Int(min(100, max(0, newGain)).rounded())) }
                }), range: 0...100, step: 1, label: "Base volume")
                    .frame(minHeight: 44)
                    .accessibilityLabel("Base volume")
                    .accessibilityValue(words.volume(value))
                    .accessibilityIdentifier("audio.mix.gain")
                Button {
                    edit { $0.setGain(gain == 0 ? lastAudibleGain : 0) }
                } label: {
                    if gain == 0 { Text("Unmute") } else { Text("Mute") }
                }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                .buttonStyle(.bordered)
                .accessibilityIdentifier("audio.mix.mute")
            }
        }
        .padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func fadesControl(_ value: WaveformFadePlan) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Clip-relative fades").font(.headline)
            Toggle(isOn: $fineStep) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(words("Fine adjustment", "Точная настройка")).font(.subheadline)
                    Text(fineStep ? words("Step · 1 tick", "Шаг · 1 тик") : words("Step · 0.1 s", "Шаг · 0,1 с"))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("audio.mix.precision")
            fadeRow(.fadeIn, value: value)
            Rectangle().fill(palette.hairline).frame(height: 1)
            fadeRow(.fadeOut, value: value)
            Text(words("Both fades share the clip. Shorten one to lengthen the other.",
                       "Чтобы увеличить один переход, сократите другой."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 12))
    }

    private func fadeRow(_ side: Side, value: WaveformFadePlan) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                                 : AnyLayout(HStackLayout(spacing: 4))
        let title = words.title(side)
        let limit = value.maximum(side)
        let length = value.length(side)
        let label = words.duration(length)
        return VStack(alignment: .leading, spacing: 4) {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.medium))
                    Text(label).font(.caption.monospacedDigit())
                        .accessibilityIdentifier("audio.mix." + side.rawValue + ".duration")
                    if !value.map.isUnitSpeed {
                        Text(words("Playback · ", "На таймлайне · ") + words.time(value.timelineTicks(side)))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                HStack(spacing: 0) {
                    numericButton(side == .fadeIn ? .fadeIn : .fadeOut)
                    nudgeButton(side, increase: false, disabled: length == 0)
                    nudgeButton(side, increase: true, disabled: length == limit)
                }
            }
            AdjustmentRuler(value: Binding(get: {
                limit == 0 ? 0 : Double(length) / Double(limit)
            }, set: { fraction in
                guard fraction.isFinite, limit > 0 else { return }
                let scaled = (Double(limit) * min(1, max(0, fraction))).rounded()
                edit { $0.setLength(Int64(exactly: scaled) ?? limit, for: side) }
            }), range: 0...1, label: title + " duration")
                .frame(minHeight: 44)
                .disabled(limit == 0)
                .accessibilityLabel(title)
                .accessibilityValue(label)
                .accessibilityIdentifier("audio.mix." + side.rawValue + ".slider")
            Text(words("Maximum · ", "Максимум · ") + words.time(limit))
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func nudgeButton(_ side: Side, increase: Bool, disabled: Bool) -> some View {
        let action = increase ? words("Lengthen", "Увеличить") : words("Shorten", "Сократить")
        let amount = fineStep ? words("1 tick", "1 тик") : words("0.1 s", "0,1 с")
        return Button {
            edit { $0.adjust(side, by: increase ? step : -step) }
        } label: {
            Image(systemName: increase ? "plus.circle" : "minus.circle")
                .font(.title3).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .accessibilityLabel(action + " · " + words.title(side) + " · " + amount)
        .accessibilityIdentifier("audio.mix." + side.rawValue + (increase ? ".plus" : ".minus"))
    }
}
