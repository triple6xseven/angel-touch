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
                        HStack { Spacer(); ProgressView("Finding clips"); Spacer() }
                    }
                }
            }
            .searchable(text: $query.text, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(query.feature == .captions ? "Caption text" : "File, effect or caption"))
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle("Find in timeline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Reset") {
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
            Text(name).font(.subheadline.weight(.medium))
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
        Picker("Track", selection: $query.track) {
            Text("All tracks").tag(Int?.none)
            ForEach(index.lanes) { lane in
                Text("Track \(lane.track)").tag(Optional(lane.track))
            }
        }.pickerStyle(.menu).labelsHidden().frame(minHeight: 44)
        Picker("Media", selection: $query.kind) {
            Text("All media").tag(MediaAsset.Kind?.none)
            Text("Video").tag(MediaAsset.Kind?.some(.video))
            Text("Photos").tag(MediaAsset.Kind?.some(.image))
            Text("Audio").tag(MediaAsset.Kind?.some(.audio))
        }.pickerStyle(.menu).labelsHidden().frame(minHeight: 44)
        Picker("Edit", selection: $query.feature) {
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
                        Text("At playhead · " + clock(sample))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(palette.mint)
                    }
                    HStack {
                        TextField(unit == .timecode ? "HH:MM:SS:FF" : "Source ticks", text: $address)
                            .accessibilityLabel("Source position")
                            .accessibilityIdentifier("timeline.find.address")
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .font(.body.monospacedDigit())
                        Button { address = "" } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                        }.buttonStyle(.borderless).accessibilityLabel("Use playhead position")
                            .disabled(address.isEmpty)
                    }
                    Picker("Source units", selection: $unit) {
                        Text("30 fps timecode").tag(TimelineTimecode.Unit.timecode)
                        Text("600 Hz ticks").tag(TimelineTimecode.Unit.ticks)
                    }.pickerStyle(.segmented).onChange(of: unit) { _, _ in address = "" }
                    if request == nil {
                        Text(address.isEmpty ? "The playhead is outside this clip. Enter a source position."
                             : "Enter a position inside this file. The end boundary is excluded.")
                            .font(.footnote).foregroundStyle(.orange)
                    } else {
                        Text(source.kind == .image ? "The source clock for a photo measures its virtual still duration." : "Find every clip that reads this exact source tick. Faster sections can skip ticks. The timecode uses the project grid.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func results(_ result: TimelineFind.Results) -> some View {
        Section {
            if result.truncated {
                Text("Showing up to \(TimelineFind.captionLimit) caption matches. Narrow your search to see more.")
                    .font(.footnote)
            }
            if result.hits.isEmpty {
                ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                       description: Text("Try a different search or reset the filters."))
            }
            ForEach(result.hits) { hit in
                if let clip = index[hit.clipID]?.clip, let asset = index.assets[clip.assetID] {
                    row(hit, clip: clip, asset: asset)
                }
            }
        } header: {
            Text("\(result.hits.count) results · timeline order")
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
                            .accessibilityLabel("Selected clip")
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
        .accessibilityHint("Reveal in timeline")
        .accessibilityIdentifier("timeline.find.reveal.\(clip.track).\(hit.tick)")
        .contextMenu {
            Button("Reveal in timeline") { open(clip, at: hit.tick) }
            if hit.tick != clip.timelineStartTicks {
                Button("Reveal clip start") { open(clip, at: clip.timelineStartTicks) }
            }
        }
    }

    @ViewBuilder private func positions(_ hit: TimelineFind.Hit) -> some View {
        Text("Timeline " + clock(hit.tick)).foregroundStyle(palette.mint)
        Text("Source " + clock(hit.sourceTick)).foregroundStyle(.secondary)
    }

    private func details(_ clip: Clip) -> String? {
        var items: [String] = []
        if clip.velocityPlan != nil { items.append("Velocity") }
        if let speed = clip.playbackSpeed { items.append(speed.label) }
        if clip.reversed { items.append("Reverse") }
        if clip.privacyMask != nil { items.append("Privacy mask") }
        if clip.chromaKey != nil { items.append("Chroma key") }
        if clip.cleanPlate != nil { items.append("Repair") }
        if clip.motion != nil { items.append("Motion") }
        if clip.visualLayout != nil { items.append("Framing") }
        if clip.colorGrade != nil { items.append("Color") }
        if clip.audioEnvelope != nil { items.append("Mix") }
        for effect in clip.pictureEffects {
            switch effect.style {
            case .cinematicGlow: items.append("Cinematic glow")
            case .rgbSplit: items.append("RGB split")
            case .cameraShake: items.append("Camera shake")
            case .cameraMotionBlur: items.append("Camera motion blur")
            case .filmGrain: items.append("Film grain")
            case .lensVignette: items.append("Lens vignette")
            case .tiltShift: items.append("Tilt shift")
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
        case .all: "All edits"
        case .captions: "Captions"
        case .effects: "Picture effects"
        case .color: "Color grade"
        case .masks: "Masks, key or repair"
        case .framing: "Framing or motion"
        case .speed: "Speed or velocity"
        case .mix: "Audio mix"
        case .reverse: "Reverse"
        }
    }
}
