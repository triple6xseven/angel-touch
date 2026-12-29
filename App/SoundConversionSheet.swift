// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

func convertText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "SoundConversion", comment: "")
}

private func convertFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: convertText(key), locale: Locale.current, arguments: arguments)
}

private typealias AudioChoice = SoundConversionPlan.Format

private enum SoundEncoding: String, CaseIterable {
    case wav, alac, aac

    init(_ format: AudioChoice) {
        switch format {
        case .wav16, .wavFloat32: self = .wav
        case .alac16, .alac24: self = .alac
        default: self = .aac
        }
    }

    var name: String {
        switch self {
        case .wav: "WAV"
        case .alac: "ALAC"
        case .aac: "AAC"
        }
    }

    func best(_ plan: SoundConversionPlan) -> AudioChoice? {
        let options = plan.formats.filter { SoundEncoding($0) == self }
        switch self {
        case .wav: return options.first
        case .alac: return options.last
        case .aac: return options.min { abs(($0.kbps ?? 0) - 160) < abs(($1.kbps ?? 0) - 160) }
        }
    }
}

private extension SoundConversionPlan.Format {
    var setting: String {
        if let kbps { return convertFormat("%lld kbps", Int64(kbps)) }
        if self == .wavFloat32 { return convertText("32-bit float") }
        return convertFormat("%lld-bit", Int64(bitDepth ?? 0))
    }

    var displayName: String {
        (fileExtension == "wav" ? "WAV" : "M4A · " + SoundEncoding(self).name) + " · " + setting
    }

    var explanation: String {
        switch self {
        case .wavFloat32: convertText("Uncompressed. Keeps the decoded float samples, including peaks above 0 dBFS.")
        case .wav16: convertText("Uncompressed. Rounds each sample to 16 bits. Quiet sounds can change.")
        case .alac16: convertText("Lossless compression after rounding to 16 bits. The final size depends on the sound.")
        case .alac24: convertText("Lossless compression after rounding to 24 bits. The final size depends on the sound.")
        default: convertText("Lossy compression. A lower bitrate usually saves space and can make detail less clear. Compare both versions before saving.")
        }
    }
}

private func conversionMessage(_ error: Error) -> String {
    if error is SoundShelf.Issue { return soundIssue(error) }
    switch error as? SoundConversionPlan.Issue {
    case .invalidSource: return convertText("This sound changed. Close this window and open the current copy.")
    case .unsupported: return convertText("This format is unavailable for this recording. For peaks above 0 dBFS use WAV 32-bit float.")
    case .tooLarge: return convertText("Audio files are limited to 2 GiB. Try a smaller format or a shorter recording.")
    case .busy: return convertText("Another window is converting audio. Wait for it to finish and try again.")
    case .verification: return convertText("The new file did not pass verification. Try another format. The original is unchanged.")
    default: return convertText("Could not save this copy. Check available storage and try again.")
    }
}

/// A fresh task for each submitted option and item revision. Providers and the
/// audition player retain a lease on the generated file only while needed.
@MainActor
struct SoundConversionSheet: View {
    private struct Request {
        let id = UUID()
        let choice: AudioChoice
    }

    private struct ResultFile {
        let id: UUID
        let file: SharedAudioFile
        let actual: SoundConversionPlan.Output
        let original: SoundConversionFile
    }

    let item: SoundShelf.Item
    @Environment(\.dismiss) private var dismiss
    @Environment(\.soundShelfStore) private var store
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var phase
    @StateObject private var player = SoundShelfPlayer()
    @State private var preparation = UUID()
    @State private var plan: SoundConversionPlan?
    @State private var choice: AudioChoice = .wavFloat32
    @State private var request: Request?
    @State private var meter: AudioFilePlan.Progress?
    @State private var failure: String?
    @State private var output: ResultFile?
    @State private var saving = false
    @State private var saved = false
    @State private var worker: Task<ResultFile, Error>?
    @State private var stopping = false

    var body: some View {
        let current = request
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let plan {
                        sourceCard(plan)
                        if let output { receipt(output, plan: plan) }
                        else if let meter { conversionStatus(meter) }
                        else { controls(plan) }
                    } else if failure == nil {
                        ProgressView(convertText("Checking the original and available encoders"))
                            .frame(maxWidth: .infinity, minHeight: 140)
                    }
                    if let failure {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("conversion.issue")
                        if plan == nil {
                            Button(proText("Try again")) { self.failure = nil; preparation = UUID() }
                                .frame(minHeight: 44).accessibilityIdentifier("conversion.retry")
                        }
                    }
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(16).frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if player.id != nil { SoundShelfPlayerView(player: player, previous: nil, next: nil) }
            }
            .background(palette.ground)
            .navigationTitle(convertText("Convert or compress"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Close")) { worker?.cancel(); player.stop(); dismiss() }
                        .accessibilityIdentifier("conversion.close")
                }
            }
        }
        .task(id: preparation) { await inspect(preparation) }
        .task(id: current?.id) { if let current { await run(current) } }
        .onDisappear { worker?.cancel(); player.stop() }
        .fileExporter(isPresented: $saving, item: output?.file,
                      contentTypes: output.map { [$0.file.contentType] } ?? [],
                      defaultFilename: output?.file.url.deletingPathExtension().lastPathComponent,
                      onCompletion: { response in
            switch response {
            case .success: saved = true
            case .failure(let error):
                if (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    failure = proText("The audio file could not be saved. Try another location.")
                }
            }
        })
    }

    private func sourceCard(_ plan: SoundConversionPlan) -> some View {
        let ext = item.filename.split(separator: ".").last.map { String($0).uppercased() } ?? ""
        return HStack(spacing: 12) {
            Image(systemName: "waveform").font(.title2).foregroundStyle(palette.lavender)
                .frame(width: 46, height: 46).background(palette.lavender.opacity(0.1), in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: item.title).font(.headline).lineLimit(2).truncationMode(.middle)
                Text(verbatim: ext + " · " + bytes(item.bytes) + " · " + proFormat("%lld Hz · %lld ch · %.2f s",
                    Int64(plan.sampleRate), Int64(plan.channels), plan.duration))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("conversion.source")
    }

    @ViewBuilder
    private func controls(_ plan: SoundConversionPlan) -> some View {
        let selection = SoundEncoding(choice)
        let choices = plan.formats.filter { SoundEncoding($0) == selection }
        VStack(alignment: .leading, spacing: 10) {
            Text(convertText("Format")).font(.headline)
            let columns = [GridItem(.adaptive(minimum: type.isAccessibilitySize ? 132 : 76), spacing: 8)]
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(SoundEncoding.allCases, id: \.self) { family in
                    if let suggested = family.best(plan) {
                        option(family.name, selected: family == selection, id: "type." + family.rawValue) {
                            if family != selection { choice = suggested; failure = nil }
                        }
                    }
                }
            }
        }
        VStack(alignment: .leading, spacing: 10) {
            Text(selection == .aac ? convertText("Target bitrate") : convertText("Sample depth")).font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: type.isAccessibilitySize ? 156 : 104), spacing: 8)],
                      spacing: 8) {
                ForEach(choices, id: \.self) { format in
                    option(format.setting, selected: format == choice, id: "format." + format.rawValue) {
                        choice = format
                        failure = nil
                    }
                }
            }
            Text(choice.explanation).font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("conversion.tradeoff")
        }
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: choice.displayName).font(.headline.monospacedDigit())
                .accessibilityIdentifier("conversion.choice")
            if selection == .alac {
                Text(convertFormat("PCM before compression · %@", bytes(plan.estimatedBytes(for: choice))))
                    .font(.subheadline.monospacedDigit())
                    .accessibilityIdentifier("conversion.estimate")
            } else {
                let predicted = plan.estimatedBytes(for: choice)
                Text(convertFormat("Estimated size · %@", bytes(predicted)))
                    .font(.subheadline.monospacedDigit())
                    .accessibilityIdentifier("conversion.estimate")
                comparison(input: item.bytes, output: predicted, estimate: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        Button {
            guard request == nil, plan.formats.contains(choice) else { return }
            failure = nil
            let submission = Request(choice: choice)
            meter = .init(id: submission.id)
            request = submission
        } label: {
            Label(convertText("Create copy"), systemImage: "waveform.badge.plus")
                .font(.headline).foregroundStyle(palette.ground)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("conversion.start")
        Text(convertText("Keeps the original sample rate and channels. The new copy excludes source tags and artwork."))
            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func option(_ title: String, selected: Bool, id: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title).font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(selected ? palette.ground : Color.primary)
                .frame(maxWidth: .infinity, minHeight: 46).padding(.horizontal, 4)
                .background(selected ? palette.mint : palette.raised, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("conversion." + id)
    }

    private func comparison(input: Int64, output: Int64, estimate: Bool) -> some View {
        let largest = Double(max(1, max(input, output)))
        let gain = 100 * (1 - Double(output) / max(1, Double(input)))
        let title: String
        if abs(gain) < 0.05 {
            title = convertText("About the same size")
        } else if gain > 0 {
            title = convertFormat("%.1f%% smaller", gain)
        } else {
            title = convertFormat("%.1f%% larger", -gain)
        }
        return VStack(alignment: .leading, spacing: 7) {
            sizeBar(convertText("Original"), value: input, largest: largest, tint: palette.lavender)
            sizeBar(estimate ? convertText("Estimate") : convertText("Copy"),
                    value: output, largest: largest, tint: palette.mint)
            Text(verbatim: (estimate ? "≈ " : "") + title).font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(gain > 0 ? palette.mint : Color.secondary)
                .accessibilityIdentifier(estimate ? "conversion.predictedDelta" : "conversion.actualDelta")
        }
        .padding(.top, 4)
    }

    private func sizeBar(_ name: String, value: Int64, largest: Double, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(name)
                Spacer(minLength: 0)
                Text(verbatim: bytes(value)).monospacedDigit()
            }.font(.caption)
            GeometryReader { area in
                Capsule().fill(palette.raised)
                    .overlay(alignment: .leading) {
                        Capsule().fill(tint)
                            .frame(width: max(1, area.size.width * Double(value) / largest))
                    }
            }.frame(height: 7)
        }
        .accessibilityElement(children: .combine)
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func conversionStatus(_ progress: AudioFilePlan.Progress) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if stopping {
                Text(convertText("Stopping conversion"))
            } else {
                Text(progress.fraction < 0.6 ? convertText("Creating the audio copy") : convertText("Verifying the complete file"))
            }
            if progress.fraction == 0 { ProgressView() }
            else { ProgressView(value: progress.fraction).tint(palette.mint) }
            Button(proText("Cancel")) {
                stopping = true
                worker?.cancel()
            }
            .disabled(stopping || worker == nil)
            .frame(minHeight: 46).accessibilityIdentifier("conversion.cancel")
        }
    }

    @ViewBuilder
    private func receipt(_ result: ResultFile, plan: SoundConversionPlan) -> some View {
        let output = result.actual
        VStack(alignment: .leading, spacing: 9) {
            Label(convertText("Copy verified"), systemImage: "checkmark.seal.fill")
                .font(.subheadline.weight(.semibold)).foregroundStyle(palette.mint)
                .accessibilityIdentifier("conversion.verified")
            Text(verbatim: output.format.displayName).font(.headline)
                .accessibilityIdentifier("conversion.specs")
            Text(proFormat("%lld Hz · %lld ch · %.2f s", Int64(output.sampleRate),
                           Int64(output.channels), output.duration))
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            if let rate = output.measuredKbps {
                Text(convertFormat("Measured AAC bitrate · %.1f kbps", rate))
                    .font(.caption.monospacedDigit()).accessibilityIdentifier("conversion.measured")
            }
            comparison(input: plan.sourceBytes, output: output.bytes, estimate: false)
        }
        .padding(14).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .draggable(result.file)

        VStack(alignment: .leading, spacing: 9) {
            Text(convertText("Listen from the same position")).font(.headline)
            let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                option(convertText("A · Original"), selected: player.id == item.id, id: "original") {
                    compare(result, original: true)
                }
                option(convertText("B · Copy"), selected: player.id == result.id, id: "copy") {
                    compare(result, original: false)
                }
            }
            if let levels = output.levels {
                Text(convertFormat("Sample peak · %@ → %@", decibels(levels.input.peakDB), decibels(levels.output.peakDB)))
                    .font(.caption.monospacedDigit()).accessibilityIdentifier("conversion.peak")
                Text(convertFormat("RMS · %@ → %@", decibels(levels.input.rmsDB), decibels(levels.output.rmsDB)))
                    .font(.caption.monospacedDigit()).accessibilityIdentifier("conversion.rms")
                if levels.output.peak > 1 {
                    Label(convertText("Peaks above 0 dBFS may distort during playback."), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                Text(convertText("These readings show level changes. Listen to judge detail and compression."))
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        ShareLink(item: result.file, preview: SharePreview(Text(verbatim: result.file.url.lastPathComponent),
                                                         icon: Image(systemName: "waveform"))) {
            Label(proText("Share audio"), systemImage: "square.and.arrow.up")
                .font(.headline).foregroundStyle(palette.ground)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("conversion.share")
        Button {
            guard result.file.isCurrent else {
                failure = conversionMessage(SoundConversionPlan.Issue.verification)
                return
            }
            player.pause()
            saved = false
            saving = true
        } label: {
            Label(proText("Save to Files"), systemImage: "folder").frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered).disabled(saving)
        .accessibilityIdentifier("conversion.files")
        SaveSoundButton(item: result.file, proposedName: proposedName(output.format))
        if saved { Label(proText("Copy saved"), systemImage: "checkmark.circle").font(.subheadline) }
        Button(convertText("Try another setting")) {
            player.stop()
            self.output = nil
            saved = false
            failure = nil
        }
        .frame(minHeight: 46).disabled(saving)
        .accessibilityIdentifier("conversion.another")
        Text(convertText("Save or share the copy before closing. Your original stays in the library."))
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func proposedName(_ format: AudioChoice) -> String {
        let suffix = " · " + format.displayName
        let name = String(item.title.prefix(max(1, SoundShelf.maximumTitleLength - suffix.count))) + suffix
        return (try? SoundShelf.title(name)) ?? format.displayName
    }

    private func decibels(_ db: Double?) -> String {
        guard let db else { return "−∞ dBFS" }
        return convertFormat("%.1f dBFS", db)
    }

    private func compare(_ result: ResultFile, original: Bool) {
        guard phase == .active, output?.id == result.id else { return }
        let id = original ? item.id : result.id
        if id == player.id { player.togglePlayback(); return }
        let offset = player.position
        let resume = player.id == nil || player.isPlaying
        let prior = player.audition
        do {
            if original { try result.original.check() }
            else if !result.file.isCurrent { throw SoundConversionPlan.Issue.verification }
            try player.play(original ? result.original.url : result.file.url, id: id,
                            title: original ? convertText("A · Original") : convertText("B · Copy"),
                            matching: prior, at: offset, autoplay: resume)
            failure = nil
        } catch {
            failure = (error is SoundConversionPlan.Issue) ? conversionMessage(error)
                : soundText("Could not play this local sound.")
        }
    }

    private func inspect(_ identity: UUID) async {
        guard plan == nil else { return }
        do {
            let url = try await store.conversionSource(item)
            let available = try await SoundConversionEngine.inspect(item: item, source: url)
            guard !Task.isCancelled, preparation == identity, let first = available.formats.first else { return }
            plan = available
            choice = first
        } catch {
            guard !Task.isCancelled, preparation == identity else { return }
            failure = conversionMessage(error)
        }
    }

    private func run(_ step: Request) async {
        guard step.id == request?.id, !Task.isCancelled else { return }
        defer {
            if step.id == request?.id {
                meter = nil
                worker = nil
                stopping = false
                request = nil
            }
        }
        let task = Task { @MainActor in
            try Task.checkCancellation()
            let source = try await store.conversionSource(item)
            let original = try SoundConversionFile(source, failure: .invalidSource)
            let owner = try AudioShareDirectory()
            // Errors never authorize removing another writer's output. A
            // successful shared result holds its directory until release.
            defer { owner.discardEmptyFolder() }
            let name = "Angel-" + step.choice.rawValue + "." + step.choice.fileExtension
            let url = owner.url.appendingPathComponent(name)
            let receipt = try await SoundConversionEngine.write(item: item, source: source,
                format: step.choice, destination: url) { fraction in
                Task { @MainActor in meter?.accept(fraction, for: step.id) }
            }
            let shared = try SharedAudioFile.converted(receipt, url: url, owner: owner)
            try Task.checkCancellation()
            try original.check()
            let current = try await store.conversionSource(item)
            guard current == source else { throw SoundConversionPlan.Issue.invalidSource }
            return ResultFile(id: step.id, file: shared, actual: receipt, original: original)
        }
        worker = task
        do {
            let result = try await withTaskCancellationHandler(operation: {
                try await task.value
            }, onCancel: { task.cancel() })
            guard !Task.isCancelled, step.id == request?.id, !stopping else { return }
            output = result
        } catch {
            if !Task.isCancelled, step.id == request?.id, !stopping, !(error is CancellationError) {
                failure = conversionMessage(error)
            }
        }
    }
}
