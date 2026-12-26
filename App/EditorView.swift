import EditingCore
import SwiftUI
import AVKit
import Combine
import PhotosUI
import UniformTypeIdentifiers
import CoreTransferable

// A PhotosPicker movie can be several GB. Import a temporary file, not Data.
private struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let source = received.file
            let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension
            let target = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            do { try FileManager.default.copyItem(at: source, to: target) }
            catch {
                try? FileManager.default.removeItem(at: target)
                throw error
            }
            return PickedMovie(url: target)
        }
    }
}

enum EditorPalette {
    static let ground = Color(red: 0.045, green: 0.054, blue: 0.073)
    static let panel = Color(red: 0.085, green: 0.100, blue: 0.129)
    static let raised = Color(red: 0.125, green: 0.145, blue: 0.179)
    static let mint = Color(red: 0.46, green: 0.93, blue: 0.79)
    static let lavender = Color(red: 0.75, green: 0.70, blue: 0.98)
    static let hairline = Color.white.opacity(0.13)
}

private func timeLabel(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max / 100) else { return "--:--" }
    let ticks = Int((seconds * 100).rounded(.down))
    return String(format: "%d:%02d.%02d", ticks / 6000, (ticks / 100) % 60, ticks % 100)
}

private struct SectionLine: View {
    let title: String
    let detail: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.headline.weight(.semibold))
            Spacer(minLength: 4)
            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

private struct DeckButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(EditorPalette.raised, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }
}

private enum DeskError: LocalizedError {
    case empty, cannotSplit, photosUnavailable, selectionChanged, invalidFraming, invalidHighlightSource, staleHighlights
    case invalidCaptionSource, staleCaptionReview, noCaptions, captionDestinationExists
    case invalidBeatSource, staleBeatGuide, noNearbyBeat, seekInProgress
    var errorDescription: String? {
        switch self {
        case .empty: return "Add a video, photo or audio file first."
        case .cannotSplit: return "Pause and scrub to a point inside the selected clip, then tap Split."
        case .photosUnavailable: return "Photos could not deliver this movie. Try downloading it to your device or selecting it in Files."
        case .selectionChanged: return "The selected clip has changed. Open Framing again."
        case .invalidFraming: return "Choose valid source regions for a photo or video."
        case .invalidHighlightSource: return "Select a forward-playing video clip to scan for highlights."
        case .staleHighlights: return "The selected source clip or canvas changed. Scan for highlights again."
        case .invalidCaptionSource: return "Select a forward-playing video or audio clip to generate captions."
        case .staleCaptionReview: return "The selected clip or its source captions changed. Open caption review again."
        case .noCaptions: return "The current timeline has no captions to export."
        case .captionDestinationExists: return "The temporary subtitle destination already exists. Try again."
        case .invalidBeatSource: return "Select a forward-playing video or audio clip to find beats."
        case .staleBeatGuide: return "The beat guide is no longer current. Select its source and find beats again."
        case .noNearbyBeat: return "No beat marker is within 200 ms of the playhead and strictly inside the selected clip. Navigate closer to a marker or use Split here."
        case .seekInProgress: return "Wait for the current timeline seek to finish before using a beat marker."
        }
    }
}

@MainActor
private final class CutDesk: ObservableObject {
    @Published private(set) var project = Project()
    @Published private(set) var selectedID: UUID?
    @Published private(set) var busy: String?
    @Published private(set) var exported: URL?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published var note: String?
    @Published private(set) var activeScanProfile: EditingProfile?
    var scanningHighlights: Bool { activeScanProfile != nil }
    @Published var highlightReview: HighlightReviewRequest?
    @Published var captionReview: CaptionReviewRequest?
    @Published private(set) var transcribingCaptions = false
    @Published private(set) var captionTimeline = CaptionPreviewIndex(cues: [])
    @Published private(set) var exportedSRT: URL?
    @Published private(set) var beatResult: BeatScan.Result?
    @Published private(set) var scanningBeats = false
    @Published private(set) var beatNotice: String?
    @Published private(set) var seekPending = false
    var beatGuide: BeatGuide? { beatResult?.guide }
    private var seekToken = UUID()
    let player = AVPlayer()
    private var prepared: PreparedMedia?
    private var history: ProjectHistory?
    private var restored = false
#if DEBUG
    private var demoAttempted = false
#endif

    var selection: Clip? { project.clips.first { $0.id == selectedID } }
    var ordered: [Clip] { project.clips.sorted {
        ($0.track, $0.timelineStartTicks) < ($1.track, $1.timelineStartTicks)
    } }
    var length: Int64 { project.clips.map { $0.timelineStartTicks + $0.sourceDurationTicks }.max() ?? 0 }
    func asset(_ clip: Clip) -> MediaAsset? { project.assets.first { $0.id == clip.assetID } }
    private func storage() throws -> URL {
        let fm = FileManager.default
        let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                appropriateFor: nil, create: true).appendingPathComponent("ZXCWorkspace", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("project.json")
    }

    private func run(_ label: String, _ work: @MainActor () async throws -> Void) async {
        guard busy == nil else { return }
        busy = label
        defer { busy = nil }
        player.pause()
        do { try await work() }
        catch is CancellationError { }
        catch { if !Task.isCancelled { note = error.localizedDescription } }
    }

    private func replace(_ value: Project, selecting id: UUID?, persist: Bool = true) async throws {
        try value.validate()
        let nextCaptions = try CaptionTimeline.projected(project: value)
        // Caption metadata is on source assets, but it is not part of the MP4
        // render graph. Edit/undo captions without decoding the entire timeline
        // again or losing the user's preview playhead.
        let sourcesChanged = value.assets.count != project.assets.count ||
            zip(value.assets, project.assets).contains { pair in
                pair.0.id != pair.1.id || pair.0.filename != pair.1.filename ||
                pair.0.kind != pair.1.kind || pair.0.durationTicks != pair.1.durationTicks
            }
        let mediaChanged = sourcesChanged || value.clips != project.clips ||
            value.canvasWidth != project.canvasWidth || value.canvasHeight != project.canvasHeight ||
            (!value.clips.isEmpty && prepared == nil)
        let next: PreparedMedia?
        if mediaChanged {
            if value.clips.isEmpty { next = nil } else { next = try await MediaPipeline.prepare(value) }
        } else { next = prepared }
        if persist { try JSONEncoder().encode(value).write(to: storage(), options: .atomic) }
        if value != project { exportedSRT = nil }
        let previousSelection = selectedID
        prepared = next
        project = value
        captionTimeline = CaptionPreviewIndex(cues: nextCaptions)
        refreshBeatGuide()
        if mediaChanged {
            seekToken = UUID()
            seekPending = false
            if let exported { try? FileManager.default.removeItem(at: exported) }
            exported = nil
            player.replaceCurrentItem(with: next?.makePlayerItem())
        }
        let focus = value.clips.first { $0.id == id } ?? ordered.first
        selectedID = focus?.id
        if let focus, mediaChanged || focus.id != previousSelection { seek(to: focus.timelineStartTicks) }
    }
    private func commit(_ value: Project, selecting id: UUID?) async throws {
        guard value != project else { return }
        var next = try history ?? ProjectHistory(project, capacity: 30)
        try next.edit { $0 = value }
        try await replace(value, selecting: id)
        setHistory(next)
    }
    private func setHistory(_ value: ProjectHistory) {
        history = value
        canUndo = value.canUndo
        canRedo = value.canRedo
    }

    func restore() async {
        guard !restored else { return }
        restored = true
        await run("Opening workspace") {
            let url = try storage()
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                let value = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
                try await replace(value, selecting: nil, persist: false)
            } catch {
                // Preserve the last draft before allowing a new one to overwrite it.
                let backup = url.deletingPathExtension().appendingPathExtension("recovery.json")
                try Data(contentsOf: url).write(to: backup, options: .atomic)
                throw error
            }
        }
    }
    func undo(_ forwards: Bool) async {
        guard var next = history, forwards ? next.canRedo : next.canUndo else { return }
        await run(forwards ? "Redoing edit" : "Undoing edit") {
            if forwards { next.redo() } else { next.undo() }
            try await replace(next.current, selecting: selectedID)
            setHistory(next)
        }
    }
    func choose(_ clip: Clip) {
        guard busy == nil, project.clips.contains(clip) else { return }
        refreshBeatGuide()
        player.pause()
        selectedID = clip.id
        seek(to: clip.timelineStartTicks)
    }
    func seek(to ticks: Int64) {
        // The regular seek and Split here semantics stay unchanged. Beat
        // controls additionally wait for this precise seek to finish rather
        // than reading an old AVPlayer time while a requested jump is pending.
        let token = UUID()
        seekToken = token
        seekPending = true
        player.seek(to: CMTime(value: ticks, timescale: Project.timescale),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.seekToken == token else { return }
                self.seekPending = false
            }
        }
    }

    /// Check the exact source clip snapshot and source identity, not merely its
    /// asset ID. Call on edits, navigation/actions and returning to the app.
    func refreshBeatGuide() {
        guard let result = beatResult else { return }
        if !BeatScan.isCurrent(result, project: project) {
            beatResult = nil
            beatNotice = "Beat guide cleared because its source clip or audio changed. Find beats again."
        }
    }

    func clearBeatGuide() {
        guard busy == nil else { return }
        beatResult = nil
        beatNotice = nil
    }

    func findBeats() async {
        await run("Finding beat markers") {
            guard let clip = selection, let medium = asset(clip), medium.kind != .image, !clip.reversed
            else { throw DeskError.invalidBeatSource }
            refreshBeatGuide()
            scanningBeats = true
            defer { scanningBeats = false }
            let result = try await BeatScan.analyze(asset: medium, clip: clip)
            try Task.checkCancellation()
            guard selection == clip, BeatScan.isCurrent(result, project: project)
            else { throw DeskError.staleBeatGuide }
            guard let guide = result.guide, !guide.timelineTicks.isEmpty else {
                beatNotice = "No reliable beat markers were found from \(result.observationCount) measured audio windows." +
                    (beatResult == nil ? " No guide was created." : " Your existing guide is unchanged.")
                return
            }
            beatResult = result
            beatNotice = nil
        }
    }

    private func playheadTick() -> Int64? {
        let tick = CMTimeConvertScale(player.currentTime(), timescale: Project.timescale,
                                      method: .roundHalfAwayFromZero)
        guard tick.isNumeric, tick.value >= 0 else { return nil }
        return tick.value
    }

    func navigateBeat(forward: Bool) {
        guard busy == nil, !seekPending else { return }
        refreshBeatGuide()
        guard let guide = beatGuide else { note = DeskError.staleBeatGuide.localizedDescription; return }
        player.pause()
        guard let tick = playheadTick() else { return }
        let marker = forward ? guide.next(after: tick) : guide.previous(before: tick)
        guard let marker else {
            beatNotice = forward ? "No later beat marker." : "No earlier beat marker."
            return
        }
        beatNotice = nil
        seek(to: marker)
    }

    func splitOnBeat() async {
        guard !seekPending else { note = DeskError.seekInProgress.localizedDescription; return }
        await run("Splitting on beat") {
            refreshBeatGuide()
            guard let guide = beatGuide else { throw DeskError.staleBeatGuide }
            // run() has paused playback; capture once, then split at the
            // confirmed project tick. There is no seek-then-read operation.
            guard let clip = selection, let tick = playheadTick(),
                  let marker = guide.nearest(to: tick, within: 120, inside: clip),
                  marker > clip.timelineStartTicks,
                  marker < clip.timelineStartTicks + clip.sourceDurationTicks,
                  abs(marker - tick) <= 120 else { throw DeskError.noNearbyBeat }
            var value = project
            let right = try value.split(clipID: clip.id, atTimelineTick: marker)
            try await commit(value, selecting: right)
            let label = timeLabel(Double(marker) / Double(Project.timescale))
            beatNotice = "Split on beat at " + label + ". Undo is available." +
                (beatResult == nil ? " The source guide was cleared because its clip changed." : "")
        }
    }
    private func append(_ urls: [URL]) async throws {
        var next = project
        var latest: UUID?
        var imported: [MediaAsset] = []
        do {
            for url in urls {
                try Task.checkCancellation()
                let asset = try await MediaPipeline.importFile(url)
                imported.append(asset)
                let lane = asset.kind == .audio ? 1 : 0
                let end = next.clips.filter { $0.track == lane }.map { $0.timelineStartTicks + $0.sourceDurationTicks }.max() ?? 0
                let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks, timelineStartTicks: end, track: lane)
                next.assets.append(asset)
                next.clips.append(clip)
                latest = clip.id
                try next.validate()
            }
            if let latest { try await commit(next, selecting: latest) }
        } catch {
            for asset in imported {
                try? MediaPipeline.discardUncommittedImport(asset)
            }
            throw error
        }
    }
    func importFiles(_ urls: [URL]) async { await run("Importing media") { try await append(urls) } }
    func importPhotoMovie(_ item: PhotosPickerItem) async {
        await run("Importing from Photos") {
            guard let file = try await item.loadTransferable(type: PickedMovie.self) else { throw DeskError.photosUnavailable }
            defer { try? FileManager.default.removeItem(at: file.url) }
            try await append([file.url])
        }
    }
    func split() async {
        guard let clip = selection else { return }
        let current = player.currentTime()
        await run("Splitting clip") {
            let tick = CMTimeConvertScale(current, timescale: Project.timescale, method: .roundHalfAwayFromZero)
            guard tick.isNumeric, tick.value > clip.timelineStartTicks,
                  tick.value < clip.timelineStartTicks + clip.sourceDurationTicks else { throw DeskError.cannotSplit }
            var value = project
            let right = try value.split(clipID: clip.id, atTimelineTick: tick.value)
            try await commit(value, selecting: right)
        }
    }
    func duplicate() async {
        guard let clip = selection else { return }
        await run("Duplicating clip") {
            var value = project
            let copy = try value.duplicate(clipID: clip.id)
            try await commit(value, selecting: copy)
        }
    }
    func remove() async {
        guard let clip = selection else { return }
        await run("Removing clip") {
            var value = project
            try value.delete(clipID: clip.id)
            try await commit(value, selecting: nil)
        }
    }
    func trim(_ clip: Clip, start: Int64, end: Int64) async {
        await run("Trimming clip") {
            var value = project
            try value.trim(clipID: clip.id, sourceStartTicks: start, sourceDurationTicks: end - start)
            try await commit(value, selecting: clip.id)
        }
    }
    func setCanvas(width: Int, height: Int) async {
        guard project.canvasWidth != width || project.canvasHeight != height else { return }
        await run("Resizing canvas") {
            var value = project
            value.canvasWidth = width; value.canvasHeight = height
            try await commit(value, selecting: selectedID)
        }
    }
    private func frameEdit(clip: Clip, layout: ClipVisualLayout?, switchToPortrait: Bool) async throws {
        guard selection == clip, let medium = asset(clip), medium.kind != .audio,
              let index = project.clips.firstIndex(where: { $0.id == clip.id })
        else { throw DeskError.selectionChanged }
        var value = project
        value.clips[index].visualLayout = layout
        // Switching canvas and framing is one undoable edit, not two.
        if switchToPortrait, clip.visualLayout?.webcam == nil, layout?.webcam != nil {
            value.canvasWidth = 1080; value.canvasHeight = 1920
        }
        try await commit(value, selecting: clip.id)
    }
    func applyFraming(_ clip: Clip, layout: ClipVisualLayout?) async {
        await run("Preparing framed clip") {
            try await frameEdit(clip: clip, layout: layout, switchToPortrait: true)
        }
    }
    func smartCrop() async {
        await run("Detecting borders") {
            guard let clip = selection, let medium = asset(clip), medium.kind != .audio
            else { throw DeskError.invalidFraming }
            guard let region = try await MediaAnalysis.smartCrop(asset: medium, clip: clip),
                  region != .full else {
                note = "No reliable border crop found in the sampled source. Current framing is unchanged."
                return
            }
            guard selection == clip else { throw DeskError.selectionChanged }
            let old = clip.visualLayout
            guard let next = ClipVisualLayout(primary: region, webcam: old?.webcam,
                                                cameraFraction: old?.cameraFraction ?? 0.30)
            else { throw DeskError.invalidFraming }
            guard next != old else {
                note = "This crop already matches the selected clip."
                return
            }
            try await frameEdit(clip: clip, layout: next, switchToPortrait: false)
            note = "Border crop applied to the primary view from sampled media. Check the preview; Undo restores the previous framing."
        }
    }
    func scanHighlights(profile: EditingProfile = .highlights) async {
        let title: String
        switch profile {
        case .highlights: title = "Finding quick highlights"
        case .gameEvents: title = "Finding game events"
        case .removeSilence: title = "Finding quiet gaps"
        }
        await run(title) {
            guard let clip = selection, let medium = asset(clip), medium.kind == .video, !clip.reversed
            else { throw DeskError.invalidHighlightSource }
            activeScanProfile = profile
            highlightReview = nil
            defer { activeScanProfile = nil }
            let result = try await HighlightScan.suggest(asset: medium, clip: clip, profile: profile)
            try Task.checkCancellation()
            guard selection == clip, asset(clip) == medium else { throw DeskError.staleHighlights }
            let scanSummary: String
            if profile == .gameEvents {
                scanSummary = "\n" + (result.cacheHit ? "Reused sound/motion evidence" : "Fresh sound/motion scan") +
                    " · Fresh on-device text scan · \(result.observationCount) total observations."
            } else {
                scanSummary = "\n" + (result.cacheHit ? "Reused local evidence" : "Fresh local scan") +
                    " · \(result.observationCount) observations."
            }
            if result.suggestions.isEmpty {
                let explanation: String
                switch profile {
                case .highlights:
                    explanation = "No reliable moments with matching cues in the selected clip. Silent footage may return none. Your timeline is unchanged."
                case .removeSilence:
                    explanation = "No safely shortened edit was proposed. Quiet, fully unknown or wholly silent recordings may be kept unchanged. Your timeline is untouched."
                case .gameEvents:
                    explanation = "No game-event candidates met both a newly recognized event phrase and a sound or motion cue. Brief events or unsupported wording may be missed. This does not mean no kills or wins occurred. Your timeline is unchanged."
                }
                note = explanation + scanSummary
                return
            }
            guard let request = HighlightReviewRequest(original: clip, asset: medium, project: project,
                                                       suggestions: result.suggestions, profile: profile,
                                                       cacheHit: result.cacheHit, observationCount: result.observationCount) else {
                note = "The proposed edit could not be represented safely. Your source and timeline remain unchanged." + scanSummary
                return
            }
            highlightReview = request
        }
    }

    func appendHighlights(_ request: HighlightReviewRequest, ids: [UUID]) async {
        let pacing = request.profile == .removeSilence
        await run(pacing ? "Appending shorter edit" : "Appending highlight clips") {
            guard selection == request.original, asset(request.original) == request.asset,
                  project.canvasWidth == request.canvasWidth, project.canvasHeight == request.canvasHeight
            else { throw DeskError.staleHighlights }
            let accepted = Set(ids)
            let cuts = request.candidates.filter { accepted.contains($0.id) }
                .sorted { $0.sourceStartTicks < $1.sourceStartTicks }
            guard !cuts.isEmpty else { return }
            var value = project
            try value.validate()
            // Append beyond the current project's end, not just the end of one
            // lane. This cannot overlap the original audio or existing soundtrack.
            var position = length
            var first: UUID?
            for cut in cuts {
                let (next, overflow) = position.addingReportingOverflow(cut.durationTicks)
                guard !overflow else { throw TimelineError.rangeOverflow }
                let newClip = cut.clip(from: request.original, at: position)
                value.clips.append(newClip)
                first = first ?? newClip.id
                position = next
            }
            try await commit(value, selecting: first)
            if pacing {
                note = cuts.count == request.candidates.count
                    ? "The shorter montage was appended in one edit. Original media and existing clips remain. Undo removes the montage."
                    : "Selected retained segment appended. Original media and existing clips remain. Undo removes the new segment."
            } else {
                note = cuts.count == 1
                    ? "One moment appended. The original clip remains. Undo removes the new clip."
                    : "\(cuts.count) moments appended. The original clip remains. Undo removes the new clips together."
            }
        }
    }
    func autoCaptions(localeIdentifier: String) async {
        await run("Generating on-device captions") {
            guard let clip = selection, let medium = asset(clip), medium.kind != .image, !clip.reversed
            else { throw DeskError.invalidCaptionSource }
            transcribingCaptions = true
            captionReview = nil
            defer { transcribingCaptions = false }
            let cues = try await SpeechTranscriber.transcribe(asset: medium, clip: clip,
                                                              localeIdentifier: localeIdentifier)
            try Task.checkCancellation()
            guard selection == clip, asset(clip) == medium else { throw DeskError.staleCaptionReview }
            guard !cues.isEmpty else {
                note = "No speech captions were recognized on this device. Existing captions and clips remain unchanged."
                return
            }
            captionReview = CaptionReviewRequest(original: clip, asset: medium, cues: cues,
                                                  localeIdentifier: localeIdentifier)
        }
    }

    func applyCaptions(_ request: CaptionReviewRequest, cues: [CaptionCue]) async {
        await run("Saving caption edits") {
            guard selection == request.original, asset(request.original) == request.asset
            else { throw DeskError.staleCaptionReview }
            var value = project
            try value.replaceCaptions(assetID: request.original.assetID,
                                      sourceStartTicks: request.original.sourceStartTicks,
                                      sourceDurationTicks: request.original.sourceDurationTicks,
                                      with: cues)
            try await commit(value, selecting: request.original.id)
            note = "Captions saved for this source range. Preview and SRT export are available; MP4 does not yet include baked-in subtitles."
        }
    }

    func exportCaptions() async {
        await run("Preparing subtitle file") {
            guard !captionTimeline.isEmpty else { throw DeskError.noCaptions }
            let text = try CaptionTimeline.srt(project: project)
            guard !text.isEmpty else { throw DeskError.noCaptions }
            let fm = FileManager.default
            let folder = fm.temporaryDirectory
                .appendingPathComponent("ZXC-Captions-" + UUID().uuidString, isDirectory: true)
            guard !fm.fileExists(atPath: folder.path) else { throw DeskError.captionDestinationExists }
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appendingPathComponent("ZXC-Captions.srt")
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
                exportedSRT = url
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
    }
#if DEBUG
    func markEmptyLaunchIfNeeded() {
        let arguments = ProcessInfo.processInfo.arguments
        guard !arguments.contains("--zxc-demo"), !arguments.contains("--zxc-smoke"),
              !arguments.contains("--zxc-highlight-smoke"), project.clips.isEmpty else { return }
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-empty-ready")
        try? Data("ready".utf8).write(to: marker, options: .atomic)
    }
    func loadDemoIfRequested() async {
        guard ProcessInfo.processInfo.arguments.contains("--zxc-demo"),
              project.clips.isEmpty, !demoAttempted else { return }
        demoAttempted = true
        await run("Preparing demo media") {
            let marker = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-demo-ready")
            if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            let url = try await DemoFixture.make()
            defer { try? FileManager.default.removeItem(at: url) }
            try await append([url])
            // The synthetic source has a known inset and arena. Exercise the
            // actual two-region renderer, rather than a UI-only sample image.
            guard let clip = selection,
                  let game = UnitRegion(x: 0.03, y: 0.38, width: 0.94, height: 0.56),
                  let webcam = UnitRegion(x: 470.0 / 640, y: 27.0 / 360,
                                          width: 139.0 / 640, height: 102.0 / 360),
                  let layout = ClipVisualLayout(primary: game, webcam: webcam, cameraFraction: 0.30)
            else { throw DeskError.invalidFraming }
            try await frameEdit(clip: clip, layout: layout, switchToPortrait: true)
            guard selection?.visualLayout == layout, let item = player.currentItem else { throw DeskError.empty }
            // Do not signal demo readiness just because a model edit succeeded:
            // wait for the real AVPlayerItem to finish preparing for playback.
            for _ in 0..<125 where item.status == .unknown {
                try await Task.sleep(for: .milliseconds(80))
            }
            guard item.status == .readyToPlay else {
                if let error = item.error { throw error }
                throw NSError(domain: "ZXCTouch.Demo", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The demo preview did not become ready."])
            }
            try Data("ready".utf8).write(to: marker, options: .atomic)
        }
    }
#endif
    func exportMovie() async {
        await run("Rendering MP4") {
            guard let prepared else { throw DeskError.empty }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ZXC-" + UUID().uuidString).appendingPathExtension("mp4")
            do { try await MediaPipeline.export(prepared, to: url); exported = url }
            catch { try? FileManager.default.removeItem(at: url); throw error }
        }
    }
}

private struct TrimPanel: View {
    let clip: Clip
    let apply: (Int64, Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var left: Double = 0
    @State private var right: Double = 1

    private var start: Int64 { clip.sourceStartTicks }
    private var end: Int64 { start + clip.sourceDurationTicks }
    // Normalized sliders keep the controls valid even on one-tick clips.
    private func tick(_ fraction: Double) -> Int64 {
        if fraction <= 0 { return start }
        if fraction >= 1 { return end }
        let offset = Double(clip.sourceDurationTicks) * fraction
        guard offset < Double(Int64.max) else { return end }
        return start + min(clip.sourceDurationTicks, Int64(offset.rounded()))
    }
    private var leftTick: Int64 { min(tick(left), end - 1) }
    private var rightTick: Int64 { max(tick(right), leftTick + 1) }
    private func seconds(_ t: Int64) -> String { timeLabel(Double(t) / Double(Project.timescale)) }
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                SectionLine(title: "Source in", detail: seconds(leftTick))
                Slider(value: Binding(get: { left }, set: { left = min($0, right) }), in: 0...1)
                    .accessibilityLabel("Trim start").accessibilityValue(seconds(leftTick))
                SectionLine(title: "Source out", detail: seconds(rightTick))
                Slider(value: Binding(get: { right }, set: { right = max($0, left) }), in: 0...1)
                    .accessibilityLabel("Trim end").accessibilityValue(seconds(rightTick))
                Label("Keeps " + seconds(rightTick - leftTick) + ". Other clips stay in place.", systemImage: "timeline.selection")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(22).navigationTitle("Trim clip").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(leftTick, rightTick); dismiss() }
                        .disabled(leftTick == start && rightTick == end)
                }
            }
        }.presentationDetents([.medium, .large])
    }
}

private struct FramingSheet: Identifiable {
    let clip: Clip
    let asset: MediaAsset
    var id: UUID { clip.id }
}

struct EditorView: View {
    @StateObject private var desk = CutDesk()
    @State private var pickingFiles = false
    @State private var photosItem: PhotosPickerItem?
    @State private var trimming: Clip?
    @State private var framing: FramingSheet?
    @State private var highlightTask: Task<Void, Never>?
    @State private var captionTask: Task<Void, Never>?
    @State private var beatTask: Task<Void, Never>?
    @State private var showCaptions = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    private var scale: Double { Double(Project.timescale) }
    private var count: Int { desk.project.clips.count }

    var body: some View {
        GeometryReader { proxy in
            let roomy = proxy.size.width >= 720 && !typeSize.isAccessibilitySize
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    if roomy {
                        HStack(alignment: .top, spacing: 16) {
                            preview(height: min(450, max(210, proxy.size.height - 155)))
                                .frame(maxWidth: .infinity)
                            VStack(spacing: 16) { timeline; if desk.selection != nil { inspector } }
                                .frame(maxWidth: .infinity)
                        }
                    } else {
                        preview(height: min(350, max(175, proxy.size.height * 0.32)))
                        timeline
                        if desk.selection != nil { inspector }
                    }
                    exportBar
                }
                .frame(maxWidth: 1120).padding(.horizontal, roomy ? 24 : 16)
                .padding(.vertical, 16).frame(maxWidth: .infinity)
            }.background(EditorPalette.ground)
        }
        .disabled(desk.busy != nil)
        .overlay {
            if let busy = desk.busy {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        ProgressView().tint(EditorPalette.mint)
                        Text(busy).font(.subheadline.weight(.semibold))
                    }.accessibilityElement(children: .combine)
                    if desk.scanningHighlights {
                        Text(desk.activeScanProfile == .gameEvents
                             ? "Checking sound, motion and new on-screen event text locally. Text is scanned fresh each time."
                             : "Analyzing the selected video on this device.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Cancel scan") { highlightTask?.cancel() }
                            .frame(minHeight: 44)
                    } else if desk.scanningBeats {
                        Text("Measuring rhythm from local audio. No media is uploaded.")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("Cancel beat scan") { beatTask?.cancel() }
                            .frame(minHeight: 44)
                    } else if desk.transcribingCaptions {
                        Text("Recognizing speech locally. No media is uploaded.").font(.caption).foregroundStyle(.secondary)
                        Button("Cancel captions") { captionTask?.cancel() }
                            .frame(minHeight: 44)
                    }
                }.padding().background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 18))
            }
        }
        .task {
            await desk.restore()
#if DEBUG
            await desk.loadDemoIfRequested()
            desk.markEmptyLaunchIfNeeded()
            if ProcessInfo.processInfo.arguments.contains("--zxc-smoke") {
                await DebugRenderSmoke.run()
            }
            if ProcessInfo.processInfo.arguments.contains("--zxc-highlight-smoke") {
                await DebugHighlightSmoke.run()
            }
#endif
        }
        .onDisappear { desk.player.pause(); highlightTask?.cancel(); captionTask?.cancel(); beatTask?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { desk.refreshBeatGuide() }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.movie, .audio, .image], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await desk.importFiles(urls) }
            case .failure(let error):
                let e = error as NSError
                if !(e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError) { desk.note = error.localizedDescription }
            }
        }
        .onChange(of: photosItem) { _, item in
            guard let item else { return }
            Task { await desk.importPhotoMovie(item); photosItem = nil }
        }
        .sheet(item: $trimming) { clip in
            TrimPanel(clip: clip) { start, end in Task { await desk.trim(clip, start: start, end: end) } }
                .preferredColorScheme(.dark)
        }
        .sheet(item: $framing) { request in
            RegionEditor(clip: request.clip, asset: request.asset) { layout in
                Task { await desk.applyFraming(request.clip, layout: layout) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $desk.highlightReview) { request in
            HighlightReview(request: request) { ids in
                Task { await desk.appendHighlights(request, ids: ids) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $desk.captionReview) { request in
            CaptionReview(request: request) { cues in
                Task { await desk.applyCaptions(request, cues: cues) }
            }.preferredColorScheme(.dark)
        }
        .alert("Editor notice", isPresented: Binding(get: { desk.note != nil }, set: { if !$0 { desk.note = nil } })) {
            Button("OK") { desk.note = nil }
        } message: { Text(desk.note ?? "") }
    }

    private var header: some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 1) {
                Text("ZXC / TOUCH").font(.caption.monospaced().weight(.bold)).tracking(1.7)
                    .foregroundStyle(EditorPalette.mint)
                Text("Cut desk").font(.title.bold())
            }
            Spacer(minLength: 4)
            Button { Task { await desk.undo(false) } } label: { Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44) }
                .disabled(!desk.canUndo).accessibilityLabel("Undo edit")
            Button { Task { await desk.undo(true) } } label: { Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44) }
                .disabled(!desk.canRedo).accessibilityLabel("Redo edit")
        }
    }

    private func preview(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if count > 0 {
                    VideoPlayer(player: desk.player) {
                        if showCaptions, !desk.captionTimeline.isEmpty {
                            CaptionOverlay(player: desk.player, timeline: desk.captionTimeline)
                        }
                    }
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "rectangle.stack.badge.play")
                            .font(.system(size: 35, weight: .light)).foregroundStyle(EditorPalette.mint)
                        Text("Start a cut").font(.title3.bold())
                        Text("Import a clip to preview your timeline.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding()
                }
            }.frame(height: height)
            HStack {
                Label("Canvas", systemImage: "viewfinder").font(.caption.weight(.medium))
                Spacer()
                Menu {
                    Button("Portrait · 9:16") { Task { await desk.setCanvas(width: 1080, height: 1920) } }
                    Button("Landscape · 16:9") { Task { await desk.setCanvas(width: 1920, height: 1080) } }
                    Button("Square · 1:1") { Task { await desk.setCanvas(width: 1080, height: 1080) } }
                } label: {
                    HStack { Text("\(desk.project.canvasWidth) × \(desk.project.canvasHeight)"); Image(systemName: "chevron.up.chevron.down") }
                        .font(.caption.monospacedDigit()).frame(minHeight: 44)
                }.accessibilityLabel("Canvas size")
            }.padding(.horizontal, 12).background(EditorPalette.panel)
            if !desk.captionTimeline.isEmpty {
                HStack(spacing: 8) {
                    Toggle("Preview captions", isOn: $showCaptions).font(.caption.weight(.medium))
                    Spacer(minLength: 4)
                    Text("SRT only").font(.caption2.weight(.semibold)).foregroundStyle(EditorPalette.mint)
                }.padding(.horizontal, 12).padding(.bottom, 8).background(EditorPalette.panel)
            }
        }.clipShape(RoundedRectangle(cornerRadius: 16)).overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(EditorPalette.hairline)
        }
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 11) {
            SectionLine(title: "Timeline", detail: "\(count) \(count == 1 ? "clip" : "clips")  /  " + timeLabel(Double(desk.length) / scale))
            if count == 0 {
                Text("Start with a recording, a still or a soundtrack. Files stay on this device.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 7) {
                        ForEach(desk.ordered) { clip in clipButton(clip) }
                    }.padding(.vertical, 2)
                }.scrollIndicators(.visible)
            }
            if let guide = desk.beatGuide {
                BeatGuidePanel(guide: guide,
                               observationCount: desk.beatResult?.observationCount ?? 0,
                               sourceName: desk.asset(guide.sourceClip)?.filename ?? "Source clip",
                               selected: desk.selection,
                               waitingForSeek: desk.seekPending,
                               previous: { desk.navigateBeat(forward: false) },
                               next: { desk.navigateBeat(forward: true) },
                               split: { Task { await desk.splitOnBeat() } },
                               clear: { desk.clearBeatGuide() })
            }
            if let notice = desk.beatNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { fileButton; photosButton }
                VStack(spacing: 8) { fileButton; photosButton }
            }
        }.padding(14).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var fileButton: some View {
        DeckButton(title: "Files", symbol: "folder.badge.plus") { pickingFiles = true }
            .accessibilityHint("Import video, stills or audio")
    }
    private var photosButton: some View {
        PhotosPicker(selection: $photosItem, matching: .videos) {
            Label("Photos videos", systemImage: "photo.on.rectangle")
                .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 44)
                .background(EditorPalette.raised, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
    }

    private func clipButton(_ clip: Clip) -> some View {
        let asset = desk.asset(clip)
        let selected = clip.id == desk.selectedID
        let accent = clip.track == 1 ? EditorPalette.lavender : EditorPalette.mint
        let mark = asset?.kind == .audio ? "waveform" : asset?.kind == .image ? "photo" : "film"
        return Button { desk.choose(clip) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Label(asset?.filename ?? "Clip", systemImage: mark)
                    .lineLimit(1).font(.subheadline.weight(.semibold))
                Text(timeLabel(Double(clip.timelineStartTicks) / scale) + "  ·  " + timeLabel(Double(clip.sourceDurationTicks) / scale))
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 10).frame(width: 147, height: 55, alignment: .leading)
                .background(selected ? accent.opacity(0.13) : EditorPalette.raised, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(selected ? accent : EditorPalette.hairline, lineWidth: selected ? 2 : 1) }
        }.buttonStyle(.plain)
        .accessibilityLabel((asset?.filename ?? "Clip") + ", starts at " + timeLabel(Double(clip.timelineStartTicks) / scale))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func startAnalysis(_ profile: EditingProfile) {
        guard highlightTask == nil, captionTask == nil, beatTask == nil else { return }
        highlightTask = Task {
            await desk.scanHighlights(profile: profile)
            highlightTask = nil
        }
    }

    private func startCaptions(_ localeIdentifier: String) {
        guard highlightTask == nil, captionTask == nil, beatTask == nil else { return }
        captionTask = Task {
            await desk.autoCaptions(localeIdentifier: localeIdentifier)
            captionTask = nil
        }
    }

    private func startBeatScan() {
        guard highlightTask == nil, captionTask == nil, beatTask == nil else { return }
        beatTask = Task {
            await desk.findBeats()
            beatTask = nil
        }
    }

    private var captionMenu: some View {
        Menu {
            Section("On-device speech · up to 60 seconds") {
                Button("English (US)") { startCaptions("en-US") }
                Button("Russian · Русский") { startCaptions("ru-RU") }
                Button("Polish · Polski") { startCaptions("pl-PL") }
                Button("Ukrainian · Українська") { startCaptions("uk-UA") }
            }
        } label: {
            Label("Auto captions", systemImage: "captions.bubble")
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(EditorPalette.raised, in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain)
        .accessibilityHint("Choose speech language for on-device captions, up to 60 seconds of video or audio")
    }

    // Keep higher-cost OCR visibly separate from the quick analysis path.
    // These are optional review tools; none of them changes the timeline on tap.
    private var smartEditChoices: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLine(title: "Smart edits", detail: "On-device")
            HStack(spacing: 8) {
                DeckButton(title: "Quick highlights", symbol: "sparkle.magnifyingglass") {
                    startAnalysis(.highlights)
                }.accessibilityHint("Find potential moments from local sound and visual activity")
                DeckButton(title: "Remove quiet gaps", symbol: "waveform.path") {
                    startAnalysis(.removeSilence)
                }.accessibilityHint("Review a shorter montage without deleting original media or clips")
            }
            Button { startAnalysis(.gameEvents) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "text.viewfinder")
                        .font(.title3.weight(.medium)).foregroundStyle(EditorPalette.mint)
                        .frame(width: 32, height: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Game events").font(.subheadline.weight(.semibold))
                        Text("New event text + sound or motion")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("5 min max").font(.caption2.weight(.semibold))
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }.foregroundStyle(.secondary)
                }.padding(.horizontal, 10).frame(minHeight: 55)
                    .background(EditorPalette.raised, in: RoundedRectangle(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(EditorPalette.hairline) }
            }.buttonStyle(.plain)
                .accessibilityHint("Use fresh, local screen text recognition and matching activity to suggest game moments, up to 5 minutes")
        }.padding(.top, 5)
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLine(title: "Clip tools", detail: "Non-destructive")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 8)], spacing: 8) {
                DeckButton(title: "Trim", symbol: "slider.horizontal.3") {
                    desk.player.pause(); trimming = desk.selection
                }
                DeckButton(title: "Split here", symbol: "scissors") { Task { await desk.split() } }
                DeckButton(title: "Duplicate", symbol: "plus.square.on.square") { Task { await desk.duplicate() } }
                DeckButton(title: "Remove", symbol: "minus.circle") { Task { await desk.remove() } }
                if let clip = desk.selection, let asset = desk.asset(clip),
                   asset.kind != .image, !clip.reversed {
                    captionMenu
                    DeckButton(title: "Find beats", symbol: "metronome") { startBeatScan() }
                        .accessibilityHint("Create a non-destructive local beat guide from the selected video or audio, up to 5 minutes")
                }
                if let clip = desk.selection, let asset = desk.asset(clip), asset.kind != .audio {
                    DeckButton(title: "Smart Crop", symbol: "crop") { Task { await desk.smartCrop() } }
                    DeckButton(title: "Framing", symbol: "rectangle.split.1x2") {
                        desk.player.pause()
                        framing = FramingSheet(clip: clip, asset: asset)
                    }

                }
            }
            if let clip = desk.selection, let asset = desk.asset(clip), asset.kind == .video, !clip.reversed {
                smartEditChoices
            }
            if let layout = desk.selection?.visualLayout {
                HStack(spacing: 6) {
                    Image(systemName: layout.webcam != nil ? "rectangle.split.1x2" : "crop")
                    Text(layout.webcam != nil ? "Dual view applied" : "Custom crop applied")
                    Spacer()
                    Button("Reset framing") {
                        if let clip = desk.selection { Task { await desk.applyFraming(clip, layout: nil) } }
                    }.frame(minHeight: 44)
                }.font(.caption.weight(.medium))
            }
        }.padding(14).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 16))
    }

    private var exportBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = desk.exported {
                ShareLink(item: url) {
                    Label("Share or save MP4", systemImage: "square.and.arrow.up")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black)
            } else {
                Button { Task { await desk.exportMovie() } } label: {
                    Label("Export MP4", systemImage: "arrow.up.right.square")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.borderedProminent).tint(EditorPalette.mint).foregroundStyle(.black).disabled(count == 0)
            }
            if !desk.captionTimeline.isEmpty {
                if let srt = desk.exportedSRT {
                    ShareLink(item: srt) {
                        Label("Share or save SRT", systemImage: "doc.text")
                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.bordered)
                } else {
                    Button { Task { await desk.exportCaptions() } } label: {
                        Label("Export captions (.srt)", systemImage: "doc.text")
                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.bordered)
                }
                Text("Subtitles are a separate SRT file. MP4 export does not burn them into the video.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Text("Local workspace · Changes are saved automatically.")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
    }
}
