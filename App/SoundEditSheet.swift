// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

/// One sheet owns the source validation, editing history and temporary
/// result. Every render is explicit. No modified sound starts automatically.
@MainActor
struct SoundEditSheet: View {
    private struct Input {
        let recording: SoundConversionEngine.Recording
        let file: SoundConversionFile
    }

    private struct Request {
        let id = UUID()
        let edit: SoundEditPlan
    }

    private struct ResultFile {
        let id: UUID
        let file: SharedAudioFile
        let plan: SoundEditPlan
        let output: SoundConversionPlan.Output
        let measurements: SoundEditPlan.Measurements
    }

    let item: SoundShelf.Item
    @Environment(\.dismiss) private var dismiss
    @Environment(\.soundShelfStore) private var store
    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @StateObject private var player = SoundShelfPlayer()
    @State private var preparation: UUID? = UUID()
    @State private var input: Input?
    @State private var settings = SoundEditSettings(frames: 1)
    @State private var history = SoundEditHistory(SoundEditSettings(frames: 1))
    @State private var request: Request?
    @State private var meter: AudioFilePlan.Progress?
    @State private var failure: String?
    @State private var output: ResultFile?
    @State private var saving = false
    // A render is temporary. Only a successful Files export or library
    // transaction confirms that this particular copy has been kept.
    @State private var savedResult: UUID?
    @State private var libraryResult: UUID?
    @State private var discard = false

    private var unsaved: Bool {
        if let output { return savedResult != output.id && libraryResult != output.id }
        guard let input else { return false }
        return settings != SoundEditSettings(frames: input.recording.plan.frames)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.footnote).padding(.horizontal)
                        .accessibilityIdentifier("soundEdit.error")
                }
                if let output, let input {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            receipt(output, input: input)
                        }.padding(16).frame(maxWidth: 620, alignment: .leading).frame(maxWidth: .infinity)
                    }
                } else if preparation != nil || request != nil {
                    progress
                } else if let input {
                    SoundEditWorkspace(item: item, recording: input.recording, settings: $settings,
                                       history: $history, player: player, audition: { playSource(input) }) { plan in
                        player.stop()
                        failure = nil
                        let step = Request(edit: plan)
                        meter = .init(id: step.id)
                        request = step
                    }
                } else {
                    Button(proText("Try again")) { failure = nil; preparation = UUID() }
                        .frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if player.id != nil { SoundShelfPlayerView(player: player, previous: nil, next: nil) }
            }
            .background(palette.ground)
            .navigationTitle(soundEditText("Edit audio and EQ"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Close")) {
                        if unsaved { player.pause(); discard = true } else { close() }
                    }.accessibilityIdentifier("soundEdit.close")
                }
            }
        }
        .interactiveDismissDisabled(request != nil || saving || unsaved)
        .alert(soundEditText("Discard audio edits?"), isPresented: $discard) {
            Button(soundEditText("Discard edits"), role: .destructive) { close() }
            Button(proText("Cancel"), role: .cancel) {}
        } message: {
            if output != nil {
                Text(soundEditText("This WAV is temporary. Save it to Files or your sound library to keep it. Any copies you shared will stay available."))
            }
        }
        .task(id: preparation) { if let preparation { await load(preparation) } }
        .task(id: request?.id) { if let request, let input { await run(request, input) } }
        .onChange(of: phase) { _, scene in
            if scene != .active { player.pause() }
            if scene == .background { cancel() }
        }
        .onDisappear { player.stop() }
        .fileExporter(isPresented: $saving, item: output?.file,
                      contentTypes: output.map { [$0.file.contentType] } ?? [],
                      defaultFilename: output?.file.url.deletingPathExtension().lastPathComponent,
                      onCompletion: { [resultID = output?.id] response in
            guard let resultID, output?.id == resultID else { return }
            switch response {
            case .success: savedResult = resultID
            case .failure(let error):
                if (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    failure = proText("The audio file could not be saved. Try another location.")
                }
            }
        })
    }

    private var progress: some View {
        VStack(spacing: 16) {
            if preparation != nil {
                Text(soundEditText("Reading original waveform"))
            } else {
                Text((meter?.fraction ?? 0) < 0.6 ? convertText("Creating the audio copy") :
                        convertText("Verifying the complete file"))
            }
            if let meter, meter.fraction > 0 { ProgressView(value: meter.fraction).tint(palette.mint) }
            else { ProgressView() }
            Button(proText("Cancel")) { cancel() }.frame(minHeight: 44)
                .accessibilityIdentifier("soundEdit.cancel")
        }
        .padding(20).frame(maxWidth: 480)
    }

    private func cancel() {
        preparation = nil
        request = nil
        meter = nil
    }

    private func close() { cancel(); player.stop(); dismiss() }

    private func load(_ token: UUID) async {
        meter = .init(id: token)
        defer { if preparation == token { preparation = nil; meter = nil } }
        do {
            let url = try await store.conversionSource(item)
            let file = try SoundConversionFile(url, failure: .invalidSource)
            let data = try await SoundConversionEngine.analyze(item: item, source: url) { fraction in
                Task { @MainActor in meter?.accept(fraction, for: token) }
            }
            try Task.checkCancellation()
            try file.check()
            let current = try await store.conversionSource(item)
            guard current == url else { throw SoundConversionPlan.Issue.invalidSource }
            guard !Task.isCancelled, preparation == token else { return }
            settings = SoundEditSettings(frames: data.plan.frames)
            history = SoundEditHistory(settings)
            input = Input(recording: data, file: file)
        } catch {
            if !Task.isCancelled && preparation == token { failure = conversionMessage(error) }
        }
    }

    private func run(_ step: Request, _ input: Input) async {
        defer { if request?.id == step.id { request = nil; meter = nil } }
        do {
            try input.file.check()
            let url = try await store.conversionSource(item)
            guard url == input.file.url else { throw SoundConversionPlan.Issue.invalidSource }
            let owner = try AudioShareDirectory()
            defer { owner.discardEmptyFolder() }
            let destination = owner.url.appendingPathComponent("Angel-Edit.wav")
            let product = try await SoundConversionEngine.render(item: item, source: url, edit: step.edit,
                                                                 destination: destination) { fraction in
                Task { @MainActor in meter?.accept(fraction, for: step.id) }
            }
            let file = try SharedAudioFile.converted(product.output, url: destination, owner: owner)
            guard let measurements = product.measurements else { throw SoundConversionPlan.Issue.verification }
            try Task.checkCancellation()
            let current = try await store.conversionSource(item)
            try input.file.check()
            guard current == url else { throw SoundConversionPlan.Issue.invalidSource }
            guard !Task.isCancelled, request?.id == step.id else { return }
            output = ResultFile(id: step.id, file: file, plan: step.edit, output: product.output, measurements: measurements)
        } catch {
            if !Task.isCancelled && request?.id == step.id { failure = conversionMessage(error) }
        }
    }

    private func playSource(_ input: Input) {
        guard phase == .active else { return }
        do {
            try input.file.check()
            let start = Double(settings.selection.lowerBound) / Double(input.recording.plan.sampleRate)
            try player.play(input.file.url, id: item.id, title: item.title, at: start)
            failure = nil
        } catch { failure = conversionMessage(error) }
    }

    /// The original and copy may have different lengths. Preserve the source
    /// position across trims and cuts. Switching a version always pauses it.
    private func select(_ result: ResultFile, input: Input, original: Bool) {
        guard phase == .active, output?.id == result.id else { return }
        let target = original ? item.id : result.id
        if player.id == target { player.togglePlayback(); return }
        let plan = result.plan
        let rate = Double(plan.input.sampleRate)
        let at = Int64((player.position * rate).rounded())
        let frame = original ? plan.sourceFrame(for: at) : plan.outputFrame(for: at)
        let duration = original ? plan.input.frames : plan.output.frames
        let seconds = Double(min(duration - 1, max(0, frame))) / rate
        do {
            if original { try input.file.check() }
            else if !result.file.isCurrent { throw SoundConversionPlan.Issue.verification }
            try player.play(original ? input.file.url : result.file.url, id: target,
                            title: original ? convertText("A · Original") : convertText("B · Copy"),
                            at: seconds, autoplay: false)
            failure = nil
        } catch { failure = conversionMessage(error) }
    }

    @ViewBuilder
    private func receipt(_ result: ResultFile, input: Input) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(convertText("Copy verified"), systemImage: "checkmark.seal.fill")
                .font(.headline).foregroundStyle(palette.mint).accessibilityIdentifier("soundEdit.ready")
            Text(soundEditText("WAV · 32-bit float") + " · " +
                 ByteCountFormatter.string(fromByteCount: result.file.bytes, countStyle: .file))
                .font(.subheadline.monospacedDigit())
            let frames = result.output.frames
            Text(soundEditFormat("%@ s · %lld sample frames", SoundRegion.seconds(frames, rate: result.output.sampleRate), frames))
                .font(.callout.monospacedDigit()).accessibilityIdentifier("soundEdit.actual")
            let values = result.measurements
            Text(soundEditText("Selected audio before processing and verified output")).font(.footnote)
            Text(String(format: convertText("Sample peak · %@ → %@"), db(values.beforeTone.peakDB), db(values.output.peakDB)))
                .font(.caption.monospacedDigit()).accessibilityIdentifier("soundEdit.peak")
            Text(String(format: convertText("RMS · %@ → %@"), db(values.beforeTone.rmsDB), db(values.output.rmsDB)))
                .font(.caption.monospacedDigit())
            if result.plan.runsLimiter {
                let peak = values.preLimiterPeak
                Text(soundEditFormat("Before limiter · %@", db(peak > 0 ? 20 * log10(peak) : nil)))
                    .font(.caption.monospacedDigit())
                Text(soundEditFormat("Maximum reduction · %.2f dB", values.maximumReductionDB))
                    .font(.caption.monospacedDigit()).accessibilityIdentifier("soundEdit.reduction")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .draggable(result.file)
        Label(soundEditText("Check the volume before listening. Switching versions pauses playback."), systemImage: "ear")
            .font(.footnote).foregroundStyle(.secondary)
        HStack {
            version(result, input: input, original: true)
            version(result, input: input, original: false)
        }
        ShareLink(item: result.file, preview: SharePreview(Text(verbatim: result.file.url.lastPathComponent),
                                                         icon: Image(systemName: "waveform"))) {
            Label(proText("Share audio"), systemImage: "square.and.arrow.up")
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.borderedProminent).accessibilityIdentifier("soundEdit.share")
        Button {
            guard result.file.isCurrent else {
                failure = conversionMessage(SoundConversionPlan.Issue.verification)
                return
            }
            player.pause()
            failure = nil
            saving = true
        } label: {
            Label(proText("Save to Files"), systemImage: "folder").frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.bordered).accessibilityIdentifier("soundEdit.save")
        SaveSoundButton(item: result.file, proposedName: proposedName) { kept in
            guard output?.id == result.id else { return }
            libraryResult = kept ? result.id : nil
        }
        .id(result.id)
        if savedResult == result.id || libraryResult == result.id {
            Label(proText("Copy saved"), systemImage: "checkmark.circle")
                .accessibilityIdentifier("soundEdit.saved")
        } else {
            Text(convertText("Save or share the copy before closing. Your original stays in the library."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        Button(soundEditText("Continue editing")) {
            player.stop()
            output = nil
            savedResult = nil
            libraryResult = nil
            failure = nil
        }.frame(minHeight: 44).disabled(saving).accessibilityIdentifier("soundEdit.back")
    }

    private func version(_ result: ResultFile, input: Input, original: Bool) -> some View {
        let selected = player.id == (original ? item.id : result.id)
        return Button {
            select(result, input: input, original: original)
        } label: {
            Label(original ? convertText("A · Original") : convertText("B · Copy"),
                  systemImage: selected ? (player.isPlaying ? "pause.fill" : "play.fill") : "circle")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
        }.buttonStyle(.bordered).tint(selected ? palette.mint : palette.lavender)
            .accessibilityIdentifier(original ? "soundEdit.original" : "soundEdit.copy")
    }

    private var proposedName: String {
        let suffix = " · " + soundEditText("Edited")
        let name = String(item.title.prefix(max(1, SoundShelf.maximumTitleLength - suffix.count))) + suffix
        return (try? SoundShelf.title(name)) ?? soundEditText("Edited")
    }

    private func db(_ value: Double?) -> String {
        guard let value else { return "−∞ dBFS" }
        return String(format: convertText("%.1f dBFS"), locale: Locale.current, arguments: [value])
    }
}
