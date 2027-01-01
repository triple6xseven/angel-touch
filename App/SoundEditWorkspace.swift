// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Numeric fields and the waveform share the same half-open range. Every
/// visible control edits a draft in this sheet, never a project or source.
@MainActor
struct SoundEditWorkspace: View {
    private typealias Point = SoundEditWindow.Point
    private enum Section: String { case region, tone, save }

    let item: SoundShelf.Item
    let recording: SoundConversionEngine.Recording
    @Binding var settings: SoundEditSettings
    @Binding var history: SoundEditHistory
    @ObservedObject var player: SoundShelfPlayer
    let audition: () -> Void
    let render: (SoundEditPlan) -> Void
    @State private var section: Section = .region
    @State private var active: Point = .start
    @State private var window: SoundEditWindow
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type

    init(item: SoundShelf.Item, recording: SoundConversionEngine.Recording,
         settings: Binding<SoundEditSettings>, history: Binding<SoundEditHistory>, player: SoundShelfPlayer,
         audition: @escaping () -> Void, render: @escaping (SoundEditPlan) -> Void) {
        self.item = item
        self.recording = recording
        _settings = settings
        _history = history
        self.player = player
        self.audition = audition
        self.render = render
        _window = State(initialValue: SoundEditWindow(input: recording.plan))
    }

    private var input: SoundConversionPlan { recording.plan }
    private var range: Range<Int64> { settings.selection }
    private var controls: AnyLayout {
        type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 5))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(verbatim: item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button {
                    history.undo()
                    restore()
                } label: { Image(systemName: "arrow.uturn.backward").frame(minWidth: 44, minHeight: 44) }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!history.canUndo).accessibilityLabel(soundEditText("Undo audio edit"))
                    .accessibilityIdentifier("soundEdit.undo")
                Button {
                    history.redo()
                    restore()
                } label: { Image(systemName: "arrow.uturn.forward").frame(minWidth: 44, minHeight: 44) }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!history.canRedo).accessibilityLabel(soundEditText("Redo audio edit"))
                    .accessibilityIdentifier("soundEdit.redo")
                Menu {
                    Button(soundEditText("Reset audio edits")) {
                        settings = SoundEditSettings(frames: input.frames)
                        commit()
                        window.setZoom(1, around: 0)
                    }
                    Button(soundEditText("Select all")) { settings.selection = 0..<input.frames; commit() }
                } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
                    .accessibilityLabel(soundEditText("More editing options"))
            }
            .padding(.horizontal, 14)
            controls {
                tab(.region, soundEditText("Range"))
                tab(.tone, soundEditText("Gain and EQ"))
                tab(.save, soundEditText("Output"))
            }
            .padding(.horizontal, 14).padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch section {
                    case .region: region
                    case .tone: SoundEditTone(source: recording, settings: $settings, commit: commit)
                    case .save: summary
                    }
                }
                .padding(14).frame(maxWidth: 700, alignment: .leading).frame(maxWidth: .infinity)
            }.id(section)
        }
        .tint(palette.mint)
    }

    private func tab(_ value: Section, _ label: String) -> some View {
        Button {
            commit()
            section = value
        } label: {
            Text(label).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(section == value ? palette.ground : palette.mint)
                .background(section == value ? palette.mint : palette.panel, in: RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(section == value ? .isSelected : [])
        .accessibilityIdentifier("soundEdit.tab." + value.rawValue)
    }

    @ViewBuilder
    private var region: some View {
        SoundEditWaveform(recording: recording, settings: $settings, window: $window, active: $active,
                          player: player, commit: commit)
        controls {
            ForEach(SoundRegion.Mode.allCases, id: \.self) { choice in
                Button {
                    settings.mode = choice
                    commit()
                } label: {
                    Text(choice.title).font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(settings.mode == choice ? palette.raised : palette.ground, in: Capsule())
                        .foregroundStyle(settings.mode == choice ? palette.mint : Color.secondary)
                }.buttonStyle(.plain)
                    .accessibilityAddTraits(settings.mode == choice ? .isSelected : [])
                    .accessibilityIdentifier("soundEdit.mode." + choice.rawValue)
            }
        }
        Text(settings.mode.summary).font(.subheadline).foregroundStyle(.secondary)
        boundary(.start)
        boundary(.end)
        playerControls
        Text(soundEditText("Drag the nearest handle or tap a value for exact input. Plus and minus move one sample frame. The end is excluded."))
            .font(.footnote).foregroundStyle(.secondary)
        Divider()
        Text(soundEditText("Fades on the finished copy")).font(.headline)
        boundary(.fadeIn)
        boundary(.fadeOut)
        if settings.fadeIn > 0 || settings.fadeOut > 0 { resetFades }
        Button(soundEditText("Review output")) { section = .save }
            .frame(minHeight: 44)
    }

    private var playerControls: some View {
        controls {
            Button(action: audition) {
                Label(soundEditText("Play original from start point"), systemImage: "play.fill")
                    .frame(minHeight: 44)
            }.accessibilityIdentifier("soundEdit.audition")
            if let region = player.audition?.region, player.id == item.id {
                Button(soundEditText("Use A–B")) {
                    let rate = Double(input.sampleRate)
                    let lower = max(0, Int64((region.lowerBound * rate).rounded()))
                    let upper = min(input.frames, Int64((region.upperBound * rate).rounded()))
                    guard lower < upper else { return }
                    settings.selection = lower..<upper
                    commit()
                    window.setZoom(1, around: lower)
                }.frame(minHeight: 44).accessibilityIdentifier("soundEdit.importAB")
            }
        }
    }

    private func boundary(_ point: Point) -> some View {
        SoundEditBoundary(point: point, plan: input, settings: $settings, selected: point == active,
                          activate: { if point == .start || point == .end { active = point } },
                          commit: {
            commit()
            if point == .start || point == .end { reveal(point) }
        })
    }

    private func reveal(_ point: Point) {
        let value = point.position(settings)
        if value < window.visible.lowerBound || value > window.visible.upperBound {
            window.setZoom(window.zoom, around: value)
        }
    }

    private func commit() { history.commit(settings) }
    private func restore() {
        settings = history.current
        reveal(active)
    }

    private var resetFades: some View {
        Button(soundEditText("Remove both fades")) {
            settings.fadeIn = 0
            settings.fadeOut = 0
            commit()
        }.frame(minHeight: 44)
    }

    private func timing(_ value: Int64) -> String { SoundRegion.seconds(value, rate: input.sampleRate) }

    @ViewBuilder
    private var summary: some View {
        if let plan = try? SoundEditPlan(input: input, settings: settings) {
            let output = plan.output
            VStack(alignment: .leading, spacing: 10) {
                Label(soundEditText("WAV · 32-bit float"), systemImage: "waveform")
                    .font(.headline).foregroundStyle(palette.mint)
                Text(proFormat("%lld Hz · %lld ch · %.2f s", Int64(output.sampleRate),
                               Int64(output.channels), output.duration))
                    .font(.callout.monospacedDigit()).accessibilityIdentifier("soundEdit.specs")
                Text(soundEditFormat("%@ s · %lld sample frames", timing(output.frames), output.frames))
                    .monospacedDigit().accessibilityIdentifier("soundEdit.frames")
                let estimate = ByteCountFormatter.string(fromByteCount: output.estimatedBytes(for: .wavFloat32),
                                                         countStyle: .file)
                Text(soundEditFormat("Estimated file size · %@", estimate)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
            Button { render(plan) } label: {
                Label(soundEditText("Create audio copy"), systemImage: "waveform.badge.plus")
                    .font(.headline).foregroundStyle(palette.ground)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 14))
            }.buttonStyle(.plain).accessibilityIdentifier("soundEdit.render")
            Text(soundEditText("This creates a separate file. Your project and the library original stay unchanged."))
                .font(.footnote).foregroundStyle(.secondary)
            Divider()
            Text(settings.mode.title + " · " + soundEditFormat("%@ to %@ seconds", timing(range.lowerBound), timing(range.upperBound)))
                .font(.headline.monospacedDigit())
            Text(settings.mode.summary).font(.subheadline).foregroundStyle(.secondary)
            Text(soundEditFormat("Fade in %@ s · Fade out %@ s", timing(settings.fadeIn), timing(settings.fadeOut)))
            Text(soundEditFormat("Digital gain · %lld%%", Int64(settings.gainPercent)))
            if plan.runsLimiter {
                Label(soundEditText("Sample peak ceiling · −1 dBFS"), systemImage: "checkmark.shield")
            } else if recording.levels.peak > 1 {
                Text(convertText("Peaks above 0 dBFS may distort during playback.")).foregroundStyle(.orange)
            }
            ForEach(Array(SoundEqualizer.bands.enumerated()), id: \.offset) { index, hz in
                if settings.levels[index] != 0 {
                    Text(soundEditFormat("%lld Hz · %+lld dB", Int64(hz), Int64(settings.levels[index])))
                }
            }
        } else {
            if settings.mode == .cut, range == 0..<input.frames {
                Label(soundEditText("Cutting the entire recording would leave no audio. Shorten the selection."),
                      systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("soundEdit.empty")
            } else if (try? SoundRegion(frames: input.frames, selection: range, mode: settings.mode,
                                         fadeIn: settings.fadeIn, fadeOut: settings.fadeOut)) == nil {
                Label(soundEditText("The fades overlap. Shorten them to fit the new duration."),
                      systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("soundEdit.overlap")
                resetFades
            } else {
                Text(convertText("Audio files are limited to 2 GiB. Try a smaller format or a shorter recording."))
            }
            Button(soundEditText("Adjust selection")) { section = .region }.frame(minHeight: 44)
        }
    }
}
