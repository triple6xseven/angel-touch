// SPDX-License-Identifier: MIT
import SwiftUI
import QuickLook
import EditingCore

/// Keep source extraction and clip rendering distinct. Only a supplied mix
/// includes timeline edits. Both modes use the same verified file actions.
@MainActor
struct AudioFileSheet: View {
    private struct Request {
        let id = UUID()
        let plan: AudioFilePlan
        let format: AudioFilePlan.Format
    }

    let asset: MediaAsset
    var mix: ClipMixFile? = nil
    @State private var rendering: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var size
    @State private var source: AudioFileSource?
    @State private var trackID: Int32 = 0
    @State private var format = AudioFilePlan.Format.packets
    @State private var request: Request?
    @State private var meter: AudioFilePlan.Progress?
    @State private var output: SharedAudioFile?
    @State private var issue: String?
    @State private var preview: URL?
    @State private var saving = false
    @State private var saved = false
    @State private var retry = UUID()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let output {
                        result(output)
                    } else if let mix {
                        clipControls(mix)
                    } else if let source {
                        controls(source)
                    } else if issue == nil {
                        ProgressView(proText("Reading source tracks"))
                            .frame(maxWidth: .infinity, minHeight: 120)
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("audio.extract.issue")
                        if source == nil && mix == nil {
                            Button(proText("Try again")) { self.issue = nil; retry = UUID() }
                                .frame(minHeight: 44)
                        }
                    }
                }
                .frame(maxWidth: 520, alignment: .leading).padding(18)
                .frame(maxWidth: .infinity)
            }
            .background(palette.ground)
            .navigationTitle(mix == nil ? proText("Extract original audio") : soundText("Export clip audio"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(proText("Close")) { stop(); dismiss() }
                        .accessibilityIdentifier("audio.extract.close")
                }
            }
        }
        .task(id: retry) {
            guard mix == nil else { return }
            do {
                let info = try await AudioFileSource.read(asset)
                guard !Task.isCancelled, let first = info.tracks.first else { return }
                source = info
                select(first)
            } catch {
                if !Task.isCancelled { issue = message(error, default: .unsupported) }
            }
        }
        .task(id: request?.id) {
            if let request, let source { await extract(request, from: source) }
        }
        .task(id: rendering) {
            if let mix, let stamp = rendering { await render(mix, stamp: stamp) }
        }
        .quickLookPreview($preview)
        .fileExporter(isPresented: $saving, item: output,
                      contentTypes: output.map { [$0.contentType] } ?? [],
                      defaultFilename: output?.url.deletingPathExtension().lastPathComponent,
                      onCompletion: { response in
            switch response {
            case .success: saved = true
            case .failure(let error):
                if (error as NSError).domain != NSCocoaErrorDomain || (error as NSError).code != NSUserCancelledError {
                    issue = proText("The audio file could not be saved. Try another location.")
                }
            }
        })
    }

    @ViewBuilder
    private func clipControls(_ mix: ClipMixFile) -> some View {
        Label(asset.filename, systemImage: "waveform").font(.headline).lineLimit(2).truncationMode(.middle)
        Text(soundText("Only this clip’s first audio track, with its trim, speed, volume and fades. Other clips are excluded."))
            .fixedSize(horizontal: false, vertical: true)
        Text(soundText("Exports the current mix without applying changes to the project."))
            .font(.subheadline).foregroundStyle(.secondary)
        let seconds = Double(mix.clip.timelineDurationTicks) / Double(Project.timescale)
        Text(soundFormat("WAV · 48 kHz · Stereo · %.2f s", seconds)).font(.headline.monospacedDigit())
        if let meter {
            if meter.fraction > 0 && meter.fraction < 1 { ProgressView(value: meter.fraction) }
            else { ProgressView() }
            Button(soundText("Cancel export")) { stop() }
                .frame(minHeight: 44).accessibilityIdentifier("audio.clip.cancel")
        } else {
            Button {
                issue = nil
                let stamp = UUID()
                meter = .init(id: stamp)
                rendering = stamp
            } label: {
                Label(soundText("Create WAV"), systemImage: "waveform")
                    .font(.headline).foregroundStyle(palette.ground)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("audio.clip.start")
        }
    }

    private func render(_ mix: ClipMixFile, stamp: UUID) async {
        defer { if rendering == stamp { stop() } }
        do {
            let item = try await AudioFileService.shared.render(mix) { value in
                Task { @MainActor in meter?.accept(value, for: stamp) }
            }
            guard !Task.isCancelled, rendering == stamp, self.mix?.id == mix.id else { return }
            output = item
        } catch {
            if !Task.isCancelled, rendering == stamp {
                issue = (error as? ClipAudioIssue)?.localizedDescription ?? message(error, default: .writeFailed)
            }
        }
    }

    @ViewBuilder
    private func controls(_ source: AudioFileSource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(asset.filename, systemImage: "film")
                .font(.headline).lineLimit(2).truncationMode(.middle)
            Text(proText("Full original track. Trims, speed, volume and other timeline edits are excluded."))
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let selected = source.tracks.first(where: { $0.id == trackID }) {
            if source.tracks.count > 1 {
                Menu {
                    ForEach(source.tracks) { track in
                        Button {
                            select(track)
                        } label: {
                            if track.id == selected.id { Label(trackName(track), systemImage: "checkmark") }
                            else { Text(trackName(track)) }
                        }
                        .accessibilityIdentifier("audio.extract.choose.\(track.ordinal)")
                    }
                } label: {
                    HStack {
                        Image(systemName: "waveform")
                        Text(trackName(selected)).font(.headline)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .frame(minHeight: 46).contentShape(Rectangle())
                }
                .disabled(request != nil)
                .accessibilityLabel(proText("Audio track"))
                .accessibilityValue(trackName(selected))
                .accessibilityIdentifier("audio.extract.track")
            }
            if let plan = selected.plan, !plan.formats.isEmpty {
                Text(specs(plan)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("audio.extract.specs")
                VStack(spacing: 10) {
                    ForEach(plan.formats, id: \.self) { choice in
                        option(choice, plan: plan)
                    }
                }
                .disabled(request != nil)
                if plan.estimatedWaveBytes > AudioFilePlan.maximumFileBytes && plan.channels <= 2 {
                    Text(proText("WAV exceeds the 2 GiB limit for this track."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let meter {
                    VStack(alignment: .leading, spacing: 8) {
                        if meter.fraction > 0 && meter.fraction < 1 {
                            ProgressView(value: meter.fraction)
                        } else { ProgressView() }
                        Text(proText("Copying and verifying the audio")).font(.subheadline)
                        Button(proText("Cancel extraction")) { stop() }
                            .frame(minHeight: 44).accessibilityIdentifier("audio.extract.stop")
                    }
                } else {
                    Button {
                        guard request == nil else { return }
                        issue = nil
                        let step = Request(plan: plan, format: format)
                        meter = .init(id: step.id)
                        request = step
                    } label: {
                        Label(proText("Extract audio"), systemImage: "waveform.badge.plus")
                            .font(.headline).foregroundStyle(palette.ground)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
                    }
                    .buttonStyle(.plain)
                    .disabled(!plan.formats.contains(format))
                    .accessibilityIdentifier("audio.extract.start")
                    .hoverEffect(.highlight)
                }
            } else {
                Text(selected.plan.map { $0.channels <= 2 && $0.estimatedWaveBytes > AudioFilePlan.maximumFileBytes } == true
                     ? proText("WAV exceeds the 2 GiB limit for this track.")
                     : proText("This track has no supported copy format."))
                    .foregroundStyle(.secondary).accessibilityIdentifier("audio.extract.unsupported")
            }
        }
    }

    private func option(_ choice: AudioFilePlan.Format, plan: AudioFilePlan) -> some View {
        let current = format == choice
        let color = current ? palette.mint : Color.secondary
        return Button {
            issue = nil
            format = choice
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: current ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(color).font(.title3)
                VStack(alignment: .leading, spacing: 5) {
                    Text(choice == .packets ? proText("M4A · Original packets") : proText("WAV · 32-bit float"))
                        .font(.headline)
                    Text(choice == .packets
                         ? proText("Copy the encoded audio without re-encoding. Every packet is checked.")
                         : proText("Keep the decoded samples at their native rate. No new compression."))
                        .font(.subheadline).foregroundStyle(.secondary)
                    if choice == .wave {
                        Text("≈ " + bytes(plan.estimatedWaveBytes)).font(.caption.monospacedDigit())
                            .foregroundStyle(color)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading).padding(14)
            .background(current ? palette.mint.opacity(0.08) : palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(current ? palette.mint : palette.hairline) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).hoverEffect(.highlight)
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("audio.extract." + choice.rawValue)
    }

    @ViewBuilder
    private func result(_ item: SharedAudioFile) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        Label(item.format == .packets ? proText("Original packets verified") : proText("PCM samples verified"),
              systemImage: "checkmark.seal.fill")
            .font(.headline).foregroundStyle(palette.mint)
            .accessibilityIdentifier("audio.extract.verified")
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "waveform").font(.title2).foregroundStyle(palette.lavender)
                Text(verbatim: item.url.lastPathComponent).font(.headline)
                    .accessibilityIdentifier("audio.extract.filename")
                Spacer(minLength: 0)
            }
            Text(bytes(item.bytes) + " · " + resultSpecs(item))
                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            Text(proText("Drag this file to another app, or save a copy before closing."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .draggable(item)
        ShareLink(item: item, preview: SharePreview(Text(verbatim: item.url.lastPathComponent),
                                                    icon: Image(systemName: "waveform"))) {
            Label(proText("Share audio"), systemImage: "square.and.arrow.up")
                .font(.headline).foregroundStyle(palette.ground)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(palette.mint, in: RoundedRectangle(cornerRadius: 15))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("audio.extract.share")
        layout {
            Button {
                guard check(item) else { return }
                saved = false
                saving = true
            } label: {
                Label(proText("Save to Files"), systemImage: "folder").frame(maxWidth: .infinity, minHeight: 44)
            }.accessibilityIdentifier("audio.extract.save")
            Button {
                if check(item) { preview = item.url }
            } label: {
                Label(proText("Listen"), systemImage: "play.fill").frame(maxWidth: .infinity, minHeight: 44)
            }.accessibilityIdentifier("audio.extract.listen")
        }
        .buttonStyle(.bordered)
        .disabled(saving)
        SaveSoundButton(item: item)
        if saved { Label(proText("Copy saved"), systemImage: "checkmark.circle").font(.subheadline) }
        Button(mix == nil ? proText("Extract another track or format") : soundText("Back to mix")) {
            if mix != nil { dismiss(); return }
            saved = false
            output = nil
            issue = nil
        }
        .frame(minHeight: 44).disabled(saving)
        .accessibilityIdentifier("audio.extract.another")
    }

    private func check(_ item: SharedAudioFile) -> Bool {
        guard item.isCurrent else {
            issue = proText("The temporary file is unavailable. Extract the track again.")
            output = nil
            return false
        }
        issue = nil
        return true
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func trackName(_ track: AudioFileSource.Choice) -> String {
        let title = proFormat("Track %lld", Int64(track.ordinal))
        guard let tag = track.language, !tag.isEmpty, tag != "und", tag.utf8.count < 64,
              let name = locale.localizedString(forIdentifier: tag) else { return title }
        return title + " · " + name
    }

    private func resultSpecs(_ item: SharedAudioFile) -> String {
        if let plan = item.plan { return specs(plan, exported: item) }
        return soundFormat("WAV · 48 kHz · Stereo · %.2f s", item.seconds)
    }

    private func specs(_ plan: AudioFilePlan, exported: SharedAudioFile? = nil) -> String {
        let codec: String? = exported?.format == .wave ? "PCM" : plan.codec == .aac ? "AAC" : plan.codec == .alac ? "ALAC" : nil
        let details = proFormat("%lld Hz · %lld ch · %.2f s", Int64(plan.sampleRate), Int64(plan.channels), exported?.seconds ?? plan.seconds)
        return [codec, details].compactMap { $0 }.joined(separator: " · ")
    }

    private func select(_ track: AudioFileSource.Choice) {
        trackID = track.id
        format = track.plan?.formats.first ?? .packets
        issue = nil
    }

    private func stop() { request = nil; rendering = nil; meter = nil }

    private func message(_ error: Error, default fallback: AudioFileIssue) -> String {
        ((error as? AudioFileIssue) ?? fallback).localizedDescription
    }

    private func extract(_ step: Request, from original: AudioFileSource) async {
        defer { if request?.id == step.id { stop() } }
        do {
            let item = try await AudioFileService.shared.make(step.plan, from: original, as: step.format) { value in
                Task { @MainActor in meter?.accept(value, for: step.id) }
            }
            guard !Task.isCancelled, request?.id == step.id, trackID == step.plan.trackID,
                  original.identity.assetID == asset.id, step.format == format else { return }
            output = item
        } catch {
            if !Task.isCancelled, request?.id == step.id { issue = message(error, default: .writeFailed) }
        }
    }
}
