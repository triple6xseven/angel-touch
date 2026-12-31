// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Only immutable edit metadata enters this sheet. Seeking and selection are
/// performed together by the editor after the user picks a result.
@MainActor
struct TimelineFindSheet: View {
    let index: TimelinePresentationIndex
    let selectedID: UUID?
    let current: Int64
    let reveal: (Clip, Int64) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.editorPalette) private var palette
    @State private var query = TimelineFind.Query()
    @State private var address = ""
    @State private var unit = TimelineTimecode.Unit.timecode
    @State private var completed: Request?
    @State private var result: TimelineFind.Results?

    private struct Request: Equatable, Sendable {
        let query: TimelineFind.Query
        let selectedID: UUID?
        let current: Int64
    }

    private var selected: Clip? { selectedID.flatMap { index[$0]?.clip } }
    private var source: MediaAsset? { selected.flatMap { index.assets[$0.assetID] } }
    private var sample: Int64? { selected?.timeMap?.sourceSample(atTimelineTick: current) }

    private var request: Request? {
        var value = query
        if query.scope == .match {
            guard let source else { return nil }
            if address.isEmpty {
                guard sample != nil else { return nil }
            } else {
                guard source.durationTicks > 0,
                      let tick = try? TimelineTimecode.resolve(address, unit: unit, current: sample ?? 0,
                                                              duration: source.durationTicks - 1) else { return nil }
                value.sourceTick = tick
            }
        }
        return Request(query: value, selectedID: selectedID, current: current)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    controls
                    if query.scope == .match || query.scope == .sameFile {
                        sourceControls
                    }
                }
                if let request {
                    if completed == request, let result {
                        results(result)
                    } else {
                        HStack { Spacer(); ProgressView(proText("Finding clips")); Spacer() }
                    }
                }
            }
            .searchable(text: $query.text, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(proText(query.feature == .captions ? "Caption text" : "File, effect or caption")))
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(proText("Find in timeline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(proText("Close")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button(proText("Reset")) {
                        query = TimelineFind.Query()
                        address = ""
                        unit = .timecode
                    }.disabled(query == TimelineFind.Query() && address.isEmpty)
                }
            }
            .task(id: request) { await search(request) }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    scope("All clips", .all)
                    scope("At playhead", .atPlayhead)
                    scope("Same file", .sameFile)
                    scope("Match frame", .match)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    HStack { scope("All clips", .all); scope("At playhead", .atPlayhead) }
                    HStack { scope("Same file", .sameFile); scope("Match frame", .match) }
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { filters }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { filters }
            }
        }
        .buttonStyle(.borderless)
    }

    private func scope(_ name: String, _ scope: TimelineFind.Scope) -> some View {
        Button {
            query.scope = scope
        } label: {
            Text(proText(name)).font(.subheadline.weight(.medium))
                .foregroundStyle(query.scope == scope ? Color.black : Color.white)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(query.scope == scope ? palette.mint : palette.raised, in: Capsule())
        }
        .disabled((scope == .sameFile || scope == .match) && selected == nil)
        .accessibilityAddTraits(query.scope == scope ? .isSelected : [])
        .accessibilityIdentifier("timeline.find." + scope.rawValue)
        .hoverEffect(.highlight)
    }

    @ViewBuilder private var filters: some View {
        Picker(proText("Track"), selection: $query.track) {
            Text(proText("All tracks")).tag(Int?.none)
            ForEach(index.lanes) { lane in
                Text(proFormat("Track %lld", Int64(lane.track))).tag(Optional(lane.track))
            }
        }.pickerStyle(.menu).labelsHidden().frame(minHeight: 44)
        Picker(proText("Media"), selection: $query.kind) {
            Text(proText("All media")).tag(MediaAsset.Kind?.none)
            Text(proText("Video")).tag(MediaAsset.Kind?.some(.video))
            Text(proText("Photos")).tag(MediaAsset.Kind?.some(.image))
            Text(proText("Audio")).tag(MediaAsset.Kind?.some(.audio))
        }.pickerStyle(.menu).labelsHidden().frame(minHeight: 44)
        Picker(proText("Edit"), selection: $query.feature) {
            ForEach(TimelineFind.Feature.allCases, id: \.self) { item in
                Text(item.title).tag(item)
            }
        }.pickerStyle(.menu).labelsHidden().frame(minHeight: 44)
    }

    @ViewBuilder private var sourceControls: some View {
        if let source {
            VStack(alignment: .leading, spacing: 8) {
                Label(source.filename, systemImage: "doc").lineLimit(2)
                if query.scope == .match {
                    if let sample {
                        Text(proText("At playhead") + " · " + clock(sample))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(palette.mint)
                    }
                    HStack {
                        TextField(unit == .timecode ? "HH:MM:SS:FF" : proText("Source ticks"), text: $address)
                            .accessibilityLabel(proText("Source position"))
                            .accessibilityIdentifier("timeline.find.address")
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .font(.body.monospacedDigit())
                        Button { address = "" } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                        }.buttonStyle(.borderless).accessibilityLabel(proText("Use playhead position"))
                            .disabled(address.isEmpty)
                    }
                    Picker(proText("Source units"), selection: $unit) {
                        Text(proText("30 fps timecode")).tag(TimelineTimecode.Unit.timecode)
                        Text(proText("600 Hz ticks")).tag(TimelineTimecode.Unit.ticks)
                    }.pickerStyle(.segmented).onChange(of: unit) { _, _ in address = "" }
                    if request == nil {
                        Text(proText(address.isEmpty ? "The playhead is outside this clip. Enter a source position."
                             : "Enter a position inside this file. The end boundary is excluded."))
                            .font(.footnote).foregroundStyle(.orange)
                    } else {
                        Text(proText(source.kind == .image ? "The source clock for a photo measures its virtual still duration." : "Find every clip that reads this exact source tick. Faster sections can skip ticks. The timecode uses the project grid."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func results(_ result: TimelineFind.Results) -> some View {
        Section {
            if result.truncated {
                Text(proFormat("Showing up to %lld caption matches. Narrow your search to see more.", Int64(TimelineFind.captionLimit)))
                    .font(.footnote)
            }
            if result.hits.isEmpty {
                ContentUnavailableView(proText("No matches"), systemImage: "magnifyingglass",
                                       description: Text(proText("Try a different search or reset the filters.")))
            }
            ForEach(result.hits) { hit in
                if let clip = index[hit.clipID]?.clip, let asset = index.assets[clip.assetID] {
                    row(hit, clip: clip, asset: asset)
                }
            }
        } header: {
            Text(proFormat("%lld results · timeline order", Int64(result.hits.count)))
        }
    }

    private func row(_ hit: TimelineFind.Hit, clip: Clip, asset: MediaAsset) -> some View {
        Button { open(clip, at: hit.tick) } label: {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("T\(clip.track)").font(.caption.weight(.bold)).foregroundStyle(palette.mint)
                    Text(asset.filename).font(.subheadline.weight(.semibold)).lineLimit(2)
                    Spacer(minLength: 4)
                    if clip.id == selectedID {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(palette.mint)
                            .accessibilityLabel(proText("Selected clip"))
                    }
                    Image(systemName: "arrow.up.right").font(.caption).foregroundStyle(.secondary)
                }
                if let caption = hit.caption { Text(caption.text).lineLimit(3) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { positions(hit) }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 3) { positions(hit) }
                }
                .font(.caption.monospacedDigit())
                if let label = details(clip) {
                    Text(label).font(.caption).foregroundStyle(palette.lavender)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(proText("Reveal in timeline"))
        .accessibilityIdentifier("timeline.find.reveal.\(clip.track).\(hit.tick)")
        .contextMenu {
            Button(proText("Reveal in timeline")) { open(clip, at: hit.tick) }
            if hit.tick != clip.timelineStartTicks {
                Button(proText("Reveal clip start")) { open(clip, at: clip.timelineStartTicks) }
            }
        }
    }

    @ViewBuilder private func positions(_ hit: TimelineFind.Hit) -> some View {
        Text(proText("Timeline") + " " + clock(hit.tick)).foregroundStyle(palette.mint)
        Text(proText("Source") + " " + clock(hit.sourceTick)).foregroundStyle(.secondary)
    }

    private func details(_ clip: Clip) -> String? {
        var items: [String] = []
        if clip.velocityPlan != nil { items.append(proText("Velocity")) }
        if let speed = clip.playbackSpeed { items.append(speed.label) }
        if clip.reversed { items.append(proText("Reverse")) }
        if clip.privacyMask != nil { items.append(proText("Privacy mask")) }
        if clip.chromaKey != nil { items.append(proText("Chroma key")) }
        if clip.cleanPlate != nil { items.append(proText("Repair")) }
        if clip.motion != nil { items.append(proText("Motion")) }
        if clip.visualLayout != nil { items.append(proText("Framing")) }
        if clip.colorGrade != nil { items.append(proText("Color")) }
        if clip.audioEnvelope != nil { items.append(proText("Mix")) }
        for effect in clip.pictureEffects {
            switch effect.style {
            case .cinematicGlow: items.append(proText("Cinematic glow"))
            case .rgbSplit: items.append(proText("RGB split"))
            case .cameraShake: items.append(proText("Camera shake"))
            case .cameraMotionBlur: items.append(proText("Camera motion blur"))
            case .filmGrain: items.append(proText("Film grain"))
            case .lensVignette: items.append(proText("Lens vignette"))
            case .tiltShift: items.append(proText("Tilt shift"))
            }
        }
        return items.isEmpty ? nil : items.joined(separator: " · ")
    }

    private func clock(_ ticks: Int64) -> String {
        let remainder = ticks % TimelineNavigationPlan.stepTicks
        return TimelineTimecode.format(ticks) + (remainder == 0 ? "" : " +\(remainder)t")
    }

    private func open(_ clip: Clip, at tick: Int64) {
        guard completed == request, let entry = index[clip.id],
              entry.clip == clip, entry.range.contains(tick) else { return }
        reveal(clip, tick)
        dismiss()
    }

    private func search(_ request: Request?) async {
        guard let request else { return }
        if !request.query.text.isEmpty {
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
        }
        let worker = Task.detached(priority: .userInitiated) { [index] in
            TimelineFind.run(request.query, in: index, selectedID: request.selectedID, current: request.current)
        }
        let found = await withTaskCancellationHandler(operation: { await worker.value },
                                                      onCancel: { worker.cancel() })
        guard !Task.isCancelled else { return }
        result = found
        completed = request
    }
}

private extension TimelineFind.Feature {
    var title: String {
        switch self {
        case .all: proText("All edits")
        case .captions: proText("Captions")
        case .effects: proText("Picture effects")
        case .color: proText("Color grade")
        case .masks: proText("Masks, key or repair")
        case .framing: proText("Framing or motion")
        case .speed: proText("Speed or velocity")
        case .mix: proText("Audio mix")
        case .reverse: proText("Reverse")
        }
    }
}
