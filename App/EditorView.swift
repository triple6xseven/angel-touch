import EditingCore
import SwiftUI
import AVKit
import Combine
import PhotosUI
import UniformTypeIdentifiers
import CoreTransferable
import Darwin
import ImageIO

// A provider file is valid only during the Transferable import callback.
final class PickerOwnedFile: Sendable {
    let url: URL
    private let directory: URL
    init(url: URL, directory: URL) { self.url = url; self.directory = directory }
    func discard() { try? FileManager.default.removeItem(at: directory) }
    deinit { discard() }

    static func copy(_ source: URL, image: Bool) throws -> PickerOwnedFile {
        let fm = FileManager.default
        var ext = source.pathExtension
        if image, UTType(filenameExtension: ext)?.conforms(to: .image) != true {
            guard let cg = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let identifier = CGImageSourceGetType(cg),
                  let type = UTType(identifier as String), type.conforms(to: .image),
                  let inferred = type.preferredFilenameExtension else { throw DeskError.photosUnavailable }
            ext = inferred
        }
        if !image, UTType(filenameExtension: ext)?.conforms(to: .movie) != true { ext = "mov" }
        let directory = fm.temporaryDirectory.appendingPathComponent("zxc-photos-" + UUID().uuidString,
                                                                     isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let stem = source.deletingPathExtension().lastPathComponent
            let safe = !stem.isEmpty && stem != "." && stem != ".." && !stem.contains("/") &&
                !stem.contains("\\") && !stem.utf8.contains(0) ? stem : (image ? "Photo" : "Video")
            let target = directory.appendingPathComponent(safe).appendingPathExtension(ext)
            try fm.copyItem(at: source, to: target)
            return PickerOwnedFile(url: target, directory: directory)
        } catch { try? fm.removeItem(at: directory); throw error }
    }
}

private struct PickedMovie: Transferable {
    let file: PickerOwnedFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            PickedMovie(file: try PickerOwnedFile.copy(received.file, image: false))
        }
    }
}

struct PickedPhoto: Transferable {
    let file: PickerOwnedFile
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            PickedPhoto(file: try PickerOwnedFile.copy(received.file, image: true))
        }
    }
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
            Text(LocalizedStringKey(title)).font(.headline.weight(.semibold))
            Spacer(minLength: 4)
            Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

private struct BackupCheckRequest: Identifiable {
    let id = UUID()
    let draftID: String
    let document: ProjectDocument
    let title: String
    let epoch: UUID
}

private enum DeskError: LocalizedError {
    case empty, cannotSplit, photosUnavailable, selectionChanged, invalidFraming, motionConflictsWithMultiView, invalidHighlightSource, staleHighlights
    case invalidCaptionSource, staleCaptionReview, noCaptions, captionDestinationExists
    case noBurnCaptions, movieDestinationExists
    case invalidBeatSource, staleBeatGuide, noNearbyBeat, seekInProgress
    case staleAudioMix, staleColorGrade, staleBackupCheck, studioDestinationChanged, studioDestinationBusy
    var errorDescription: String? {
        switch self {
        case .empty: return "Add a video, photo or audio file first."
        case .cannotSplit: return "Pause and scrub to a point inside the selected clip, then tap Split."
        case .photosUnavailable: return "Photos could not deliver this item. Try downloading it to your device or selecting it in Files."
        case .selectionChanged: return "The selected clip has changed. Open Framing again."
        case .studioDestinationChanged: return String(localized:"The photo's project has changed. Share the photo or open Photo Studio again.")
        case .studioDestinationBusy: return String(localized:"Finish the current project task, then retry saving the photo.")
        case .invalidFraming: return "Choose valid source regions for a photo or video."
        case .motionConflictsWithMultiView: return "Choose None in Motion before switching to MultiView."
        case .invalidHighlightSource: return "Select a forward-playing video clip to scan for highlights."
        case .staleHighlights: return "The selected source clip or canvas changed. Scan for highlights again."
        case .invalidCaptionSource: return "Select a forward-playing video or audio clip to generate captions."
        case .staleCaptionReview: return "The selected clip or its source captions changed. Open caption review again."
        case .noCaptions: return "The current timeline has no captions to export."
        case .captionDestinationExists: return "The temporary subtitle destination already exists. Try again."
        case .noBurnCaptions: return "This timeline has no captions to burn into the video. Choose clean MP4 or add captions first."
        case .movieDestinationExists: return "The temporary movie destination already exists. Try exporting again."
        case .invalidBeatSource: return "Select a forward-playing video or audio clip to find beats."
        case .staleBeatGuide: return "The beat guide is no longer current. Select its source and find beats again."
        case .noNearbyBeat: return "No beat marker is within 200 ms of the playhead and strictly inside the selected clip. Navigate closer to a marker or use Split here."
        case .seekInProgress: return "Wait for the current timeline seek to finish before using a beat marker."
        case .staleAudioMix: return "The selected source clip changed. Open Audio mix again."
        case .staleColorGrade: return "The selected source clip changed. Open Color grade again."
        case .staleBackupCheck: return String(localized: "The draft or backup sizes changed. Check backup limits again.")
        }
    }
}

/// Reclaim only old, app-owned render results from prior sessions. A live
/// ShareLink may still be read by a provider after the UI changes, so successful
/// exports are never deleted merely because their in-memory receipt is replaced.
private func pruneExpiredMovieExports() {
    let fm = FileManager.default
    let deadline = Date().addingTimeInterval(-7 * 24 * 60 * 60)
    let properties: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
    let childProperties: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
    let root = fm.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath()
    guard let folders = try? fm.contentsOfDirectory(at: root,
                                                     includingPropertiesForKeys: Array(properties),
                                                     options: [.skipsHiddenFiles]) else { return }
    for folder in folders {
        let name = folder.lastPathComponent
        let movies = name.hasPrefix("ZXC-Movie-")
        let montages = name.hasPrefix("ZXC-Montage-")
        let quick = name.hasPrefix("Angel-Quick-")
        let photo = name.hasPrefix("Angel-Photo-")
        let backup = name.hasPrefix("Angel-Backup-")
        guard movies || montages || quick || photo || backup else { continue }
        let prefix = movies ? "ZXC-Movie-" : (montages ? "ZXC-Montage-" :
            (photo ? "Angel-Photo-" : (backup ? "Angel-Backup-" : "Angel-Quick-")))
        guard UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              folder.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == root.path,
              folder.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().path == root.path,
              let info = try? folder.resourceValues(forKeys: properties),
              info.isDirectory == true, info.isSymbolicLink == false,
              let modified = info.contentModificationDate, modified < deadline,
              let files = try? fm.contentsOfDirectory(at: folder,
                            includingPropertiesForKeys: Array(childProperties),
                            options: [])
        else { continue }
        let knownNames: Set<String> = backup ? ["Angel-Project.angeltouch"] : photo ? ["Angel-Photo.png", "Angel-Photo.jpg"] : movies
            ? ["ZXC-Clean.mp4", "ZXC-Captioned.mp4", "Angel-Clean.mp4", "Angel-Captioned.mp4"]
            : (montages ? ["ZXC-Montage.mp4", "ZXC-Montage-Clean.mp4", "ZXC-Montage-Captioned.mp4"]
                        : ["Angel-Timeline.m4a", "Angel-Frame.png"])
        let canonicalFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard !files.isEmpty, files.allSatisfy({ file in
            guard knownNames.contains(file.lastPathComponent),
                  file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == canonicalFolder.path,
                  let values = try? file.resourceValues(forKeys: childProperties),
                  let modified = values.contentModificationDate, modified < deadline
            else { return false }
            return values.isRegularFile == true && values.isSymbolicLink == false
        }) else { continue }
        // Unlink only enumerated, recognized files. rmdir cannot recursively
        // remove an unexpected new child even if it appears after validation.
        for file in files {
            _ = file.withUnsafeFileSystemRepresentation { path in
                guard let path else { return Int32(-1) }
                return Darwin.unlink(path)
            }
        }
        _ = folder.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.rmdir(path)
        }
    }
}

private struct MovieExport: Identifiable {
    let url: URL
    let captionStyle: CaptionBurnStyle?
    var id: URL { url }
    var name: String {
        if let captionStyle { return "Captioned MP4 · " + captionStyle.rawValue.capitalized }
        return "Clean MP4"
    }
}

@MainActor
private final class CutDesk: ObservableObject {
    @Published private(set) var project = Project()
    @Published private(set) var isProjectOpen = false
    @Published private(set) var workspaceEpoch = UUID()
    @Published private(set) var drafts: [WorkspaceDraft] = []
    @Published private(set) var backupReceipt: URL?
    @Published var backupCheck: BackupCheckRequest?
    private var projectID = WorkspaceProjects.legacyID
#if DEBUG
    // Deterministic native regression seam: only this disposable desk can
    // change the foreground admission after real preview preparation.
    private var debugFirstImportForeground: Bool?
    private var debugAfterPreviewBeforePersist: (() -> Void)?
    var pickerTestIdentity: String {
        guard ProcessInfo.processInfo.arguments.contains("--angel-picker-ui-test"),
              isProjectOpen, let clip = project.clips.first, let kind = asset(clip)?.kind,
              let path = try? WorkspaceProjects.url(for: projectID),
              FileManager.default.fileExists(atPath:path.path) else { return "" }
        return "picker|\(projectID)|\(kind.rawValue)|\(project.clips.count)"
    }
#endif
    private let recordsLastProject: Bool
    private var openingAttempt: ProjectOpenAttempt?
    private var openingJournal: URL? { try? WorkspaceProjects.folder().appendingPathComponent("opening.json") }
    var interruptedProjectID: String? {
        guard recordsLastProject, let url = openingJournal else { return nil }
        return ProjectOpenAttempt.read(at: url)?.projectID
    }
    init(recordsLastProject: Bool = true) {
        self.recordsLastProject = recordsLastProject
        previewFailureObserver = PreviewPlaybackFailureObserver(player: player) { [weak self] item in
            self?.previewPlaybackFailed(item)
        }
    }
    private func rememberCurrentProject() {
        if recordsLastProject { WorkspaceStartup.remember(projectID) }
    }

    private var operation: Task<Void, Never>?
    private var scanOperation: Task<Void, Never>?
    private var scanToken: UUID?
    fileprivate var activityScanID: UUID? { scanToken }
    @Published private(set) var scanStatus: MediaScanProgress?
    @Published private(set) var scanNotice: String?
    @Published private(set) var pendingHighlights: HighlightReviewRequest?
    @Published private(set) var pendingCaptions: CaptionReviewRequest?
    @Published private(set) var pendingCrop: CropReview?
    @Published private(set) var pendingImport: PreparedImport?
    @Published private(set) var backgroundRenderActive = false
    var canPrepareImport: Bool { scanOperation == nil && operation == nil && pendingImport == nil && !backgroundRenderActive }

    func setBackgroundRenderActive(_ value:Bool) {
        backgroundRenderActive=value
        if value { compatibilityTask?.cancel() }
    }

    /// Explicitly resume an already staged job without creating a redundant
    /// export of the currently displayed sequence. The queue retains its own
    /// immutable input and re-verifies source identity before rendering.
    @discardableResult
    func resumeStagedMovies(_ queue: BackgroundMovieQueue, crops: FastCropController,
                            foreground: Bool) -> Bool {
        guard foreground, operation == nil, scanOperation == nil, !backgroundRenderActive,
              !crops.running, !crops.saving, queue.ready, !queue.running, !queue.state.paused,
              queue.jobs.contains(where: { $0.status.queued }) else { return false }
        pausePreview()
        let started = queue.resume(afterPreviewDrain: compatibilityTask) { [weak self,weak crops] in
            self?.setBackgroundRenderActive(false)
            crops?.resumeIfForeground()
        }
        if started { setBackgroundRenderActive(true) }
        return started
    }


    @discardableResult
    func startBackgroundMovie(_ queue: BackgroundMovieQueue, crops: FastCropController,
                              style: CaptionBurnStyle?) throws -> Bool {
        guard !queue.running, !crops.running, !crops.saving else {
            throw BackgroundExportSnapshot.Issue.busy
        }
        let captured = try captureBackgroundMovie(style: style)
        pausePreview()
        let started = queue.start(captured, afterPreviewDrain: compatibilityTask) { [weak self, weak crops] in
            self?.setBackgroundRenderActive(false)
            crops?.resumeIfForeground()
        }
        // The queue claims its lane synchronously; its first graph waits for
        // the captured private task to exit, without locking the editor UI.
        if started { setBackgroundRenderActive(true) }
        return started
    }

    func captureBackgroundMovie(style:CaptionBurnStyle?=nil)throws -> BackgroundExportSnapshot {
        guard isProjectOpen else { throw BackgroundExportSnapshot.Issue.empty }
        guard operation==nil,scanOperation==nil,!backgroundRenderActive else {
            throw BackgroundExportSnapshot.Issue.busy
        }
        return try BackgroundExportSnapshot(projectKey:projectID,project:project,captionStyle:style, sequenceID:activeSequenceID)
    }

    func matchesBackgroundMovie(_ snapshot:BackgroundExportSnapshot)->Bool {
        isProjectOpen && snapshot.matches(projectKey:projectID,project:project,sequenceID:activeSequenceID)
    }

    @Published private(set) var selectedID: UUID?
    @Published private(set) var busy: String?
    // Keep at most one clean and one captioned receipt. Sharing a newly
    // rendered file cannot obscure a still-valid clean render.
    @Published private(set) var movieExports: [MovieExport] = []
    @Published private(set) var quickExports: [QuickOutputReceipt] = []
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var undoImpact: ProjectDocumentHistory.Impact?
    @Published private(set) var redoImpact: ProjectDocumentHistory.Impact?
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
    @Published private(set) var previewFailed = false
    @Published private(set) var recoveringPreview = false
    @Published private(set) var previewPlayIntent: UUID?
    func playPreview() {
        guard isProjectOpen, !seekPending, let item = player.currentItem,
              item.status != .failed, !previewFailed else { return }
        previewPlayIntent = UUID()
        player.play()
    }
    func pausePreview() {
        previewPlayIntent = nil
        player.pause()
    }
    private var previewFailureObserver: PreviewPlaybackFailureObserver?
    private var previewFailurePosition: Int64?
    private var compatiblePreviewMovie: CompatiblePreviewMovie?
    private var compatibilityTask: Task<Void, Never>?
    private var compatibilityToken: UUID?
#if DEBUG
    private var debugCompatibilityBarrier: (() async -> Void)?
#endif
    private var prepared: PreparedMedia?
    private var history: ProjectDocumentHistory?
    private var persistedDocument: ProjectDocument?
    @Published var timelineSession = TimelineEditSession()
    @Published private(set) var sequenceDocument: ProjectDocument?
    var sequences: [TimelineSequence] { sequenceDocument?.sequences ?? [] }
    var activeSequenceID: UUID? { sequenceDocument?.activeSequenceID }
    var canSwitchSequence: Bool {
        isProjectOpen && operation == nil && scanOperation == nil && pendingImport == nil &&
        pendingCrop == nil && pendingHighlights == nil && pendingCaptions == nil &&
        highlightReview == nil && captionReview == nil && !backgroundRenderActive
    }
    private var restored = false
#if DEBUG
    private var demoAttempted = false
    // A native smoke can interleave the real selection action after the
    // immutable source snapshot is captured, regardless of runner/cache speed.
    private var debugScanSnapshot: ((Clip, MediaAsset) async -> Void)?
#endif

    var selection: Clip? { project.clips.first { $0.id == selectedID } }
    var ordered: [Clip] { project.clips.sorted {
        ($0.track, $0.timelineStartTicks) < ($1.track, $1.timelineStartTicks)
    } }
    var length: Int64 { project.clips.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0 }
    func asset(_ clip: Clip) -> MediaAsset? { project.assets.first { $0.id == clip.assetID } }
    private func storage() throws -> URL { try WorkspaceProjects.url(for: projectID) }

    func refreshDrafts() {
        do { drafts = try WorkspaceProjects.list() }
        catch { note = "Projects could not be listed: " + error.localizedDescription }
    }

    private func releaseClosedProject() {
        pausePreview()
        installPreviewItem(nil)
        prepared = nil
        project = Project()
        selectedID = nil
        history = nil; persistedDocument = nil; sequenceDocument = nil
        canUndo = false; canRedo = false
        undoImpact = nil; redoImpact = nil
        highlightReview = nil; captionReview = nil
        pendingHighlights = nil; pendingCaptions = nil; pendingCrop = nil; scanNotice = nil
        // Cancellation is cooperative. A provider may hold the global scan
        // lane briefly after the old workspace closes; keep the reason
        // visible in the new workspace instead of making Import look dead.
        scanStatus = scanOperation == nil ? nil : MediaScanProgress(title:"Finishing cancellation of the previous media task")
        discardPreparedImport()
        captionTimeline = CaptionPreviewIndex(cues: [])
        beatResult = nil; beatNotice = nil
        seekToken = UUID(); seekPending = false
        // Shared movie URLs survive project navigation until temporary-file pruning.
        movieExports.removeAll(); quickExports.removeAll(); exportedSRT = nil
        refreshDrafts()
    }

    func closeProject() {
        if let attempt = openingAttempt, attempt.projectID == projectID, let url = openingJournal, isProjectOpen {
            // A deliberate navigation away is not an interrupted launch.
            try? attempt.finish(at: url)
        }
        openingAttempt = nil
        timelineSession = TimelineEditSession()
        workspaceEpoch = UUID()
        isProjectOpen = false
        pausePreview()
        operation?.cancel()
        compatibilityTask?.cancel()
        scanOperation?.cancel()
        if operation == nil { releaseClosedProject() }
    }

    func cancelOperation() { pausePreview(); operation?.cancel() }

    func requestBackupCheck(_ draft: WorkspaceDraft) async {
        guard !isProjectOpen else { return }
        await run("Checking backup limits", allowClosed: true) { [self] in
            let snapshot = try WorkspaceProjects.backupSnapshot(draft.id)
            try Task.checkCancellation()
            backupCheck = BackupCheckRequest(draftID: draft.id, document: snapshot.document,
                                             title: snapshot.title, epoch: workspaceEpoch)
        }
    }

    func createBackup(_ request: BackupCheckRequest, report: BackupPreflight) async {
        guard !isProjectOpen, operation == nil, report.fitsFormat else { return }
        await run("Preparing project backup", allowClosed: true) { [self] in
            guard workspaceEpoch == request.epoch, !isProjectOpen else { throw DeskError.staleBackupCheck }
            let snapshot = try WorkspaceProjects.backupSnapshot(request.draftID)
            guard snapshot.document == request.document, snapshot.title == request.title else {
                throw DeskError.staleBackupCheck
            }
            let checked = try await BackupPreflight.inspect(document: snapshot.document, title: snapshot.title)
            try Task.checkCancellation()
            let current = try WorkspaceProjects.backupSnapshot(request.draftID)
            guard workspaceEpoch == request.epoch, !isProjectOpen, checked == report, checked.fitsFormat,
                  current.document == request.document, current.title == request.title else {
                throw DeskError.staleBackupCheck
            }
            // The archive writer still checks and hashes each actual original;
            // the advisory preflight is not a permission to skip validation.
            let url:URL
            if BackupPreflight.usesLegacyManifest(current.document){
                url=try await PortableDraftArchive.create(project:current.document.activeProject,title:current.title)
            }else{
                url=try await PortableDraftArchive.create(document:current.document,title:current.title)
            }
            backupReceipt = url
        }
    }

    func restoreBackup(_ url: URL) async {
        guard !isProjectOpen else { return }
        await run("Restoring project backup", allowClosed: true) { [self] in
            _ = try await PortableDraftArchive.restore(url)
            refreshDrafts()
            note = String(localized: "Project restored as a separate editable draft.")
        }
    }

    func openProject(_ id: String) async {
        guard !isProjectOpen, operation == nil else { return }
        backupCheck = nil
        await run("Opening project", allowClosed: true) { [self] in
            if recordsLastProject, let url = openingJournal {
                openingAttempt = try ProjectOpenAttempt.begin(id, at: url)
            }
            let next = try WorkspaceProjects.readDocument(id)
            try await replace(next.activeProject, selecting: nil, persist: false)
            projectID = id
            persistedDocument = next
            rememberCurrentProject()
            setHistory(try ProjectDocumentHistory(next, capacity: 30))
            workspaceEpoch = UUID()
            isProjectOpen = true
            if let attempt = openingAttempt, let journal = openingJournal {
                let epoch = workspaceEpoch
                // The native player and the mounted editor may initialize
                // asynchronously. Leave the receipt armed until a ready
                // preview has survived an initial settling interval.
                Task { @MainActor [weak self] in
                    for _ in 0..<50 {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        guard let self, self.workspaceEpoch == epoch, self.openingAttempt == attempt,
                              self.isProjectOpen else { return }
                        if self.project.clips.isEmpty || self.player.currentItem?.status == .readyToPlay {
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            guard self.workspaceEpoch == epoch, self.openingAttempt == attempt,
                                  self.isProjectOpen else { return }
                            if self.project.clips.isEmpty || self.player.currentItem?.status == .readyToPlay {
                                try? attempt.finish(at: journal)
                                self.openingAttempt = nil
                                return
                            }
                        }
                    }
                }
            }
        }
        // Keep the durable warning after a failed/cancelled preparation,
        // but do not carry the in-memory ticket into another new project.
        if !isProjectOpen { openingAttempt = nil }
    }

    func deleteProject(_ id: String) async {
        guard !isProjectOpen, operation == nil else { return }
        await run("Deleting project", allowClosed: true) { [self] in
            try WorkspaceProjects.remove(id)
            if recordsLastProject { WorkspaceStartup.forget(id) }
            refreshDrafts()
        }
    }

    func newProject(persistEmpty: Bool = true) async {
        guard !isProjectOpen, operation == nil else { return }
        backupCheck = nil
        await run("Creating project", allowClosed: true) { [self] in
            let id = UUID().uuidString
            let value = Project()
            try Task.checkCancellation()
            let document = try ProjectDocument(legacy: value)
            if persistEmpty { try WorkspaceProjects.save(value, id: id) }
            try await replace(value, selecting: nil, persist: false)
            projectID = id
            persistedDocument = persistEmpty ? document : nil
            if persistEmpty { rememberCurrentProject() }
            setHistory(try ProjectDocumentHistory(document, capacity: 30))
            workspaceEpoch = UUID()
            isProjectOpen = true
        }
    }

    private func run(_ label: String, allowClosed: Bool = false, preservingPlaybackIntent: Bool = false,
                     _ work: @escaping @MainActor () async throws -> Void) async {
        guard operation == nil, isProjectOpen || allowClosed else { return }
        // A foreground edit owns admission immediately. Drain the cancelled
        // private preview renderer before preparing or changing its graph.
        let previewDrain = compatibilityTask
        previewDrain?.cancel()
        busy = label
        if preservingPlaybackIntent { player.pause() } else { pausePreview() }
        let task = Task { @MainActor in
            defer {
                busy = nil
                operation = nil
                if !isProjectOpen { releaseClosedProject() }
            }
            do {
                await previewDrain?.value
                try Task.checkCancellation(); try await work()
            }
            catch is CancellationError { }
            catch { if !Task.isCancelled { note = error.localizedDescription } }
        }
        operation = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    /// Source analysis is read-only and independently cancellable. Never
    /// stop playback or take the project mutation lock just to read a source.
    private func runScan(_ title: String,
                         _ work: @escaping @MainActor (UUID, UUID) async throws -> Void) async {
        if backgroundRenderActive {
            scanNotice = "Finish or cancel background export before starting another media scan."
            return
        }
        guard scanOperation == nil, operation == nil, isProjectOpen else { return }
        let token = UUID(), epoch = workspaceEpoch
        scanToken = token; scanStatus = MediaScanProgress(title: title); scanNotice = nil
        let task = Task { @MainActor in
            defer {
                if scanToken == token {
                    scanToken = nil; scanStatus = nil; scanOperation = nil
                }
            }
            do { try Task.checkCancellation(); try await work(token, epoch) }
            catch is CancellationError {}
            catch {
                if !Task.isCancelled, scanToken == token, workspaceEpoch == epoch {
                    scanNotice = error.localizedDescription
                }
            }
        }
        scanOperation = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    func cancelScan() { scanOperation?.cancel() }
    func clearScanNotice() { scanNotice = nil }

    private func scanProgress(token: UUID, epoch: UUID) -> MediaScanProgressSink {
        { [weak self] value in
            Task { @MainActor in
                guard let self, self.scanToken == token, self.workspaceEpoch == epoch,
                      self.scanOperation?.isCancelled == false,
                      value.timestamp >= (self.scanStatus?.timestamp ?? 0) else { return }
                self.scanStatus = value
            }
        }
    }

    private func sourceKey(_ clip: Clip, _ asset: MediaAsset, wholeFile: Bool = false) -> EvidenceCache.Key? {
        guard let url = try? MediaPipeline.mediaURL(for: asset) else { return nil }
        // Crop samples only seven bins, including in longer recordings. Use
        // the existing protected original-file stat with a canonical one-tick
        // identity key, not the evidence cache's 900s range restriction.
        // Clip equality separately protects the actual selected source range.
        return EvidenceCache.key(for: url, assetID: asset.id,
                                 startTicks: wholeFile ? 0 : clip.sourceStartTicks,
                                 durationTicks: wholeFile ? 1 : clip.sourceDurationTicks)
    }

    struct ScanSource {
        let clip: Clip
        let asset: MediaAsset
        let epoch: UUID
        let key: EvidenceCache.Key?
        let canvasWidth: Int
        let canvasHeight: Int
        let pinOffset: Int64
        var framingContext: FramingEditContext {
            FramingEditContext(clip:clip,asset:asset,epoch:epoch,
                               canvasWidth:canvasWidth,canvasHeight:canvasHeight)
        }
    }

    struct CropReview {
        let activityID = UUID()
        let source: ScanSource
        let layout: ClipVisualLayout
    }

    /// Capture at the synchronous button action, not inside the child scan task.
    /// Selection or playhead changes immediately after tapping cannot retarget it.
    func captureScanSource(forCrop: Bool = false) -> ScanSource? {
        guard isProjectOpen, let clip = selection, let medium = asset(clip) else { return nil }
        let offset: Int64
        if !seekPending, let tick = playheadTick(),
           let sourceTick = clip.timeMap?.sourceSample(atTimelineTick: tick) {
            offset = sourceTick - clip.sourceStartTicks
        } else { offset = 0 }
        return ScanSource(clip: clip, asset: medium, epoch: workspaceEpoch,
                          key: sourceKey(clip, medium, wholeFile: forCrop), canvasWidth: project.canvasWidth,
                          canvasHeight: project.canvasHeight, pinOffset: offset)
    }

    private func reviewIsCurrent(_ clip: Clip, _ asset: MediaAsset, _ key: EvidenceCache.Key?) -> Bool {
        guard project.clips.contains(clip), project.assets.contains(asset), let key else { return false }
        return sourceKey(clip, asset) == key
    }

    func reviewHighlights() {
        guard busy == nil, let pending = pendingHighlights else { return }
        pendingHighlights = nil
        guard reviewIsCurrent(pending.original, pending.asset, pending.sourceKey),
              pending.canvasWidth == project.canvasWidth, pending.canvasHeight == project.canvasHeight
        else { scanNotice = DeskError.staleHighlights.localizedDescription; return }
        highlightReview = pending
    }

    func reviewCaptions() {
        guard busy == nil, let pending = pendingCaptions else { return }
        pendingCaptions = nil
        guard reviewIsCurrent(pending.original, pending.asset, pending.sourceKey)
        else { scanNotice = DeskError.staleCaptionReview.localizedDescription; return }
        captionReview = pending
    }

    private func replace(_ value: Project, selecting id: UUID?, persist: Bool = true,
                         preservingPlayhead: Int64? = nil, document: ProjectDocument? = nil,
                         beforePersist: (@MainActor () throws -> Void)? = nil) async throws {
        try value.validate()
        let nextCaptions = try CaptionTimeline.projected(project: value)
        // Caption metadata does not alter the native preview composition or
        // clean MP4. Only the optional burned-caption output depends on it.
        let sourcesChanged = value.assets.count != project.assets.count ||
            zip(value.assets, project.assets).contains { pair in
                pair.0.id != pair.1.id || pair.0.filename != pair.1.filename ||
                pair.0.kind != pair.1.kind || pair.0.durationTicks != pair.1.durationTicks
            }
        let mediaChanged = sourcesChanged || value.clips != project.clips || value.transitions != project.transitions ||
            value.canvasWidth != project.canvasWidth || value.canvasHeight != project.canvasHeight ||
            (!value.clips.isEmpty && prepared == nil)
        let next: PreparedMedia?
        if mediaChanged {
            if value.clips.isEmpty { next = nil } else { next = try await MediaPipeline.prepare(value) }
        } else { next = prepared }
        try Task.checkCancellation()
        if persist {
            let target = try document ?? ProjectDocument(legacy: value)
            guard target.activeProject == value else { throw SequenceDocumentError.staleSequence }
#if DEBUG
            if beforePersist != nil {
                let hook = debugAfterPreviewBeforePersist
                debugAfterPreviewBeforePersist = nil
                hook?()
            }
#endif
            try beforePersist?()
            try WorkspaceProjects.saveEditingDocument(target, id: projectID, expected: persistedDocument)
            persistedDocument = target
            rememberCurrentProject()
        }
        let captionMetadataChanged = value.assets.count != project.assets.count ||
            zip(value.assets, project.assets).contains { $0.0.captionCues != $0.1.captionCues }
        if value != project { exportedSRT = nil }
        if mediaChanged {
            movieExports.removeAll()
            quickExports.removeAll()
        } else if captionMetadataChanged {
            movieExports.removeAll { $0.captionStyle != nil }
        }
        let previousSelection = selectedID
        prepared = next
        project = value
        captionTimeline = CaptionPreviewIndex(cues: nextCaptions)
        refreshBeatGuide()
        if mediaChanged {
            seekToken = UUID()
            seekPending = false
            installPreviewItem(next?.makePlayerItem())
        }
        let focus = value.clips.first { $0.id == id } ?? ordered.first
        selectedID = focus?.id
        if let focus, mediaChanged || focus.id != previousSelection {
            // Audio-only changes leave timing untouched. Reuse the single
            // canonical post-rebuild seek for the captured paused playhead.
            let position = preservingPlayhead.map { max(0, min(length, $0)) } ?? focus.timelineStartTicks
            seek(to: position)
        }
    }
    private func commit(_ value: Project, selecting id: UUID?, preservingPlayhead: Int64? = nil,
                        batch: ProjectDocumentHistory.BatchBookmark? = nil,
                        beforePersist: (@MainActor () throws -> Void)? = nil) async throws {
        guard value != project else { return }
        var next = try history ?? ProjectDocumentHistory(ProjectDocument(legacy: project), capacity: 30)
        let active = next.current.activeSequenceID
        try next.edit(batch:batch) { try $0.commitActive(value, expectedSequenceID: active) }
        try await replace(next.current.activeProject, selecting: id,
                          preservingPlayhead: preservingPlayhead, document: next.current,
                          beforePersist: beforePersist)
        setHistory(next)
    }
    private func setHistory(_ value: ProjectDocumentHistory) {
        history = value
        if sequenceDocument?.activeSequenceID != value.current.activeSequenceID {
            timelineSession=TimelineEditSession()
        }
        timelineSession.reconcile(with:value.current.activeProject)
        sequenceDocument = value.current
        canUndo = value.canUndo
        canRedo = value.canRedo
        undoImpact = value.undoImpact
        redoImpact = value.redoImpact
    }

    /// The active sequence is an explicit editing session. Do not admit an
    /// old import/review/seek into another timeline after a switch.
    private func changeSequence(_ label: String,
                                _ change: @escaping (inout ProjectDocumentHistory) throws -> Void) async {
        guard canSwitchSequence else {
            note = "Finish or dismiss the active media task before switching sequences."
            return
        }
        await run(label) { [self] in
            guard var next = history, scanOperation == nil, !backgroundRenderActive else {
                throw SequenceDocumentError.staleSequence
            }
            let old = next.current
            try change(&next)
            guard next.current != old else { return }
            let switching = old.activeSequenceID != next.current.activeSequenceID
            let unchangedPlayhead = switching ? nil : playheadTick()
            try await replace(next.current.activeProject, selecting: switching ? nil : selectedID,
                              preservingPlayhead: unchangedPlayhead, document: next.current)
            if switching {
                workspaceEpoch = UUID()
                beatResult = nil; beatNotice = nil; scanNotice = nil
                movieExports.removeAll(); quickExports.removeAll(); exportedSRT = nil
            }
            setHistory(next)
        }
    }

    func addExistingAsset(_ assetID: UUID, epoch: UUID) async {
        await run("Adding project media") { [self] in
            guard workspaceEpoch == epoch else { throw SequenceDocumentError.staleSequence }
            var value = project
            let clipID = try value.appendExistingAsset(assetID)
            try await commit(value, selecting: clipID)
        }
    }

    func selectSequence(_ id: UUID) async {
        await changeSequence("Opening sequence") { try $0.select(id) }
    }
    func createSequence(title: String) async {
        await changeSequence("Creating sequence") { history in
            let source = history.current.activeProject
            try history.edit { _ = try $0.create(title: title, canvasWidth: source.canvasWidth, canvasHeight: source.canvasHeight) }
        }
    }
    func duplicateSequence(_ id: UUID, title: String) async {
        await changeSequence("Duplicating sequence") { history in
            try history.edit { _ = try $0.duplicate(id, title: title) }
        }
    }
    func renameSequence(_ id: UUID, title: String) async {
        await changeSequence("Renaming sequence") { history in
            try history.edit { try $0.rename(id, title: title) }
        }
    }
    func removeSequence(_ id: UUID) async {
        await changeSequence("Removing sequence") { history in
            try history.edit { try $0.remove(id) }
        }
    }

    func restore() async {
        guard !restored else { return }
        restored = true
        await Task.detached(priority: .utility) { pruneExpiredMovieExports() }.value
#if DEBUG
        // Explicit disposable CI fixture only. Normal Debug and Release
        // launches exercise the same private-by-default route.
        if ProcessInfo.processInfo.arguments.contains("--angel-use-demo-workspace") {
            if (try? WorkspaceProjects.read(WorkspaceProjects.legacyID)) != nil {
                await openProject(WorkspaceProjects.legacyID)
            } else if ProcessInfo.processInfo.arguments.contains("--zxc-demo") {
                projectID = WorkspaceProjects.legacyID
                if let initial = try? ProjectDocument(legacy: project),
                   let records = try? ProjectDocumentHistory(initial) { setHistory(records) }
                persistedDocument = nil
                isProjectOpen = true
            }
            return
        }
#endif
        // In the default path do not list, decode or prepare any saved
        // project, cover, player item or media. Home is immediately visible.
        // Only consult the receipt after explicit resume opt-in; a default
        // launch must not touch the private project directory.
        guard WorkspaceStartup.resumeID() != nil else { return }
        guard let id = WorkspaceStartup.resumeID(interruptedID: interruptedProjectID) else {
            note = String(localized: "The last project did not finish opening. Open Projects to retry or create a backup.")
            return
        }
        guard let url = try? WorkspaceProjects.url(for: id),
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false else {
            WorkspaceStartup.forget(id)
            return
        }
        // Explicit opt-in; a missing/invalid project stays on Home rather
        // than selecting some other private draft as a fallback.
        await openProject(id)
    }
    func undo(_ forwards: Bool) async {
        guard var next = history, forwards ? next.canRedo : next.canUndo else { return }
        await run(forwards ? "Redoing edit" : "Undoing edit") { [self] in
            let priorSequence = activeSequenceID
            let impact = forwards ? next.redoImpact : next.undoImpact
            let batch=forwards ? next.redoBatch : next.undoBatch
            let bookmark = batch?.sequenceID == priorSequence ? (forwards ? batch?.after : batch?.before) : nil
            if forwards { next.redo() } else { next.undo() }
            let switching = next.current.activeSequenceID != priorSequence
            if switching, scanOperation != nil || pendingImport != nil || pendingCrop != nil ||
                pendingHighlights != nil || pendingCaptions != nil || highlightReview != nil || captionReview != nil || backgroundRenderActive {
                throw SequenceDocumentError.staleSequence
            }
            try await replace(next.current.activeProject,selecting:switching ? nil : (bookmark?.primaryID ?? selectedID),
                              preservingPlayhead:bookmark?.playheadTick,document:next.current)
            if switching {
                workspaceEpoch = UUID()
                beatResult = nil; beatNotice = nil; scanNotice = nil
                movieExports.removeAll(); quickExports.removeAll(); exportedSRT = nil
            }
            setHistory(next)
            if let bookmark,!switching { timelineSession.restore(bookmark,in:project) }
            // A document-wide Undo can affect a tab other than the one the
            // user is viewing. Keep selection stable, but confirm the target.
            switch impact {
            case let .sequence(id, title) where id != priorSequence:
                note = forwards ? String(localized: "Redo applied in sequence \(title).") :
                    String(localized: "Undo applied in sequence \(title).")
            case .sequences:
                note = forwards ? String(localized: "Redo updated several sequences.") :
                    String(localized: "Undo updated several sequences.")
            case .mediaCatalog:
                note = forwards ? String(localized: "Redo updated project media.") :
                    String(localized: "Undo updated project media.")
            default: break
            }
        }
    }
    func choose(_ clip: Clip) {
        guard busy == nil, project.clips.contains(clip) else { return }
        refreshBeatGuide()
        pausePreview()
        selectedID = clip.id
        seek(to: clip.timelineStartTicks)
    }
    private func installPreviewItem(_ item: AVPlayerItem?, compatible: CompatiblePreviewMovie? = nil, preservingPlaybackIntent: Bool = false) {
        if !preservingPlaybackIntent { previewPlayIntent = nil }
        previewFailureObserver?.bind(item)
        player.replaceCurrentItem(with: item)
        compatiblePreviewMovie = compatible
        previewFailed = false
        previewFailurePosition = nil
    }

    private func previewPlaybackFailed(_ failed: AVPlayerItem) {
        guard player.currentItem === failed, !previewFailed else { return }
        previewFailed = true
        previewFailurePosition = playheadTick() ?? selection?.timelineStartTicks ?? 0
        // For a small authored composition, try one verified offline preview.
        // Notification delivery is independent of item.status and may occur
        // while the first project-open operation is finishing. A newer item,
        // user navigation or a closed project cancels admission immediately.
        guard failed.videoComposition != nil else { return }
        Task { @MainActor [weak self, weak failed] in
            for _ in 0..<50 {
                guard let self, let failed, self.player.currentItem === failed,
                      self.previewFailed else { return }
                if self.isProjectOpen, self.operation == nil {
                    guard !self.backgroundRenderActive, let prepared = self.prepared,
                          MediaPipeline.canRenderCompatiblePreview(prepared) else { return }
                    await self.recoverCompatiblePreview(from: failed)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    private func recoverCompatiblePreview(from failed: AVPlayerItem) async {
        guard player.currentItem === failed, previewFailed, let graph = prepared,
              MediaPipeline.canRenderCompatiblePreview(graph), operation == nil,
              compatibilityTask == nil, isProjectOpen, !backgroundRenderActive else { return }
        let snapshot = project, epoch = workspaceEpoch, token = UUID()
        compatibilityToken = token
        recoveringPreview = true
        // A failed preroll is not a user-initiated edit. Keep the mounted
        // workspace and its navigation usable while rendering private media.
        // Leave the failed item paused until the replacement is verified.
        player.pause()
        let task = Task { @MainActor [self] in
            defer {
                if compatibilityToken == token {
                    compatibilityTask = nil; compatibilityToken = nil
                    recoveringPreview = false
                    if player.currentItem === failed, previewFailed { previewPlayIntent = nil }
                }
            }
            do {
#if DEBUG
                if let debugCompatibilityBarrier { await debugCompatibilityBarrier() }
#endif
                try Task.checkCancellation()
                let movie = try await MediaPipeline.renderCompatiblePreview(graph)
                try Task.checkCancellation()
                guard compatibilityToken == token, isProjectOpen, workspaceEpoch == epoch,
                      project == snapshot, player.currentItem === failed, previewFailed,
                      operation == nil, !backgroundRenderActive else { throw CancellationError() }
                let position = previewFailurePosition ?? playheadTick() ?? selection?.timelineStartTicks ?? 0
                let intent = previewPlayIntent
                seekToken = UUID(); seekPending = false
                installPreviewItem(AVPlayerItem(url: movie.url), compatible: movie, preservingPlaybackIntent: true)
                seek(to: min(length, max(0, position)), resuming: intent)
            } catch is CancellationError {} catch {
                if !Task.isCancelled, isProjectOpen, workspaceEpoch == epoch,
                   player.currentItem === failed { note = error.localizedDescription }
            }
        }
        compatibilityTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    func cancelCompatiblePreview() {
        pausePreview()
        if let compatibilityTask { compatibilityTask.cancel() }
        else if recoveringPreview { operation?.cancel() }
    }

    func retryPreview() async {
        guard isProjectOpen,operation==nil,!project.clips.isEmpty else {return}
        guard !backgroundRenderActive else {note="Finish or cancel the background export first.";return}
        recoveringPreview = true
        defer { recoveringPreview = false }
        await run("Retrying preview") { [self] in
            let snapshot=project,epoch=workspaceEpoch
            let position=previewFailurePosition ?? playheadTick() ?? selection?.timelineStartTicks ?? 0
            let next=try await MediaPipeline.prepare(snapshot)
            try Task.checkCancellation()
            guard isProjectOpen,workspaceEpoch==epoch,project==snapshot else {throw CancellationError()}
            prepared=next;seekToken=UUID();seekPending=false
            installPreviewItem(next.makePlayerItem())
            seek(to:min(length,max(0,position)))
        }
    }

    func seek(to ticks: Int64, resuming intent: UUID? = nil) {
        if intent == nil { previewPlayIntent = nil }
        if previewFailed {
            previewFailurePosition = min(length, max(0, ticks))
            seekToken = UUID(); seekPending = false
            return
        }
        let item = player.currentItem, epoch = workspaceEpoch
        // The regular seek and Split here semantics stay unchanged. Beat
        // controls additionally wait for this precise seek to finish rather
        // than reading an old AVPlayer time while a requested jump is pending.
        let token = UUID()
        seekToken = token
        seekPending = true
        player.seek(to: CMTime(value: ticks, timescale: Project.timescale),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekToken == token else { return }
                self.seekPending = false
                if let intent, self.previewPlayIntent == intent {
                    guard finished, self.isProjectOpen, self.workspaceEpoch == epoch,
                          self.player.currentItem === item, item?.status != .failed,
                          !self.previewFailed, UIApplication.shared.applicationState == .active else {
                        self.previewPlayIntent = nil
                        return
                    }
                    self.player.play()
                }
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
        guard busy == nil, scanOperation == nil else { return }
        beatResult = nil
        beatNotice = nil
    }

    func findBeats(source: ScanSource) async {
        await runScan("Finding beat markers") { [self] token, epoch in
            let clip = source.clip, medium = source.asset
            guard source.epoch == epoch, medium.kind != .image, !clip.reversed,
                  reviewIsCurrent(clip, medium, source.key)
            else { throw DeskError.invalidBeatSource }
            refreshBeatGuide()
            scanningBeats = true
            defer { scanningBeats = false }
            let result = try await BeatScan.analyze(asset: medium, clip: clip, progress: scanProgress(token: token, epoch: epoch))
            try Task.checkCancellation()
            guard workspaceEpoch == epoch, BeatScan.isCurrent(result, project: project)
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
        pausePreview()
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
        guard !backgroundRenderActive else { return }
        guard !seekPending else { note = DeskError.seekInProgress.localizedDescription; return }
        await run("Splitting on beat") { [self] in
            refreshBeatGuide()
            guard let guide = beatGuide else { throw DeskError.staleBeatGuide }
            // run() has paused playback; capture once, then split at the
            // confirmed project tick. There is no seek-then-read operation.
            guard let clip = selection, let tick = playheadTick(),
                  let marker = guide.nearest(to: tick, within: 120, inside: clip),
                  marker > clip.timelineStartTicks,
                  marker < clip.timelineStartTicks + clip.timelineDurationTicks,
                  abs(marker - tick) <= 120 else { throw DeskError.noNearbyBeat }
            var value = project
            let right = try value.split(clipID: clip.id, atTimelineTick: marker)
            try await commit(value, selecting: right)
            let label = timeLabel(Double(marker) / Double(Project.timescale))
            beatNotice = "Split on beat at " + label + ". Undo is available." +
                (beatResult == nil ? " The source guide was cleared because its clip changed." : "")
        }
    }
    func splitOnMeasuredBeat(_ marker: Int64, target: Clip, guide: BeatGuide, epoch: UUID) async {
        guard !backgroundRenderActive else { return }
        await run("Splitting on beat") { [self] in
            refreshBeatGuide()
            guard workspaceEpoch == epoch, beatGuide == guide, project.clips.contains(target),
                  let kind=asset(target)?.kind,kind == .video || kind == .image,
                  guide.permitsCut(at:marker,inside:target)
            else { throw DeskError.staleBeatGuide }
            var value = project
            let right = try value.split(clipID: target.id, atTimelineTick: marker)
            try await commit(value, selecting: right)
            beatNotice = String(localized:"Picture split on the chosen beat. Undo is available.")
        }
    }

    private func append<Source>(_ sources: [Source],
                                importing: @MainActor (Source) async throws -> MediaAsset) async throws {
        var next = project
        var latest: UUID?
        var imported: [MediaAsset] = []
        do {
            for source in sources {
                try Task.checkCancellation()
                let asset = try await importing(source)
                imported.append(asset)
                let lane = asset.kind == .audio ? 1 : 0
                let end = next.clips.filter { $0.track == lane }.map { $0.timelineStartTicks + $0.timelineDurationTicks }.max() ?? 0
                let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks, timelineStartTicks: end, track: lane)
                next.assets.append(asset)
                next.clips.append(clip)
                latest = clip.id
                try next.validate()
            }
            try Task.checkCancellation()
            if let latest { try await commit(next, selecting: latest) }
        } catch {
            for asset in imported {
                try? MediaPipeline.discardUncommittedImport(asset)
            }
            throw error
        }
    }
    private func append(_ urls: [URL]) async throws {
        try await append(urls) { try await MediaPipeline.importFile($0) }
    }
    func importFiles(_ urls: [URL]) async { await run("Importing media") { [self] in try await append(urls) } }

    /// Keep the photo editor alive until the media copy, preview composition
    /// and project save all succeed. A failed import can be retried or shared.
    func applyCreatorBatch(_ plan:TimelineBatchEditPlan,epoch:UUID,sequenceID:UUID) async {
        guard isProjectOpen,workspaceEpoch==epoch,activeSequenceID==sequenceID,
              !seekPending,!backgroundRenderActive,operation==nil else{return}
        await run("Editing selected clips") { [self] in
            guard workspaceEpoch==epoch,activeSequenceID==sequenceID,project==plan.projectBefore else{
                throw TimelineBatchEditPlan.Failure.staleProject
            }
            let bookmark=ProjectDocumentHistory.BatchBookmark(sequenceID:sequenceID,before:plan.before,after:plan.after)
            try await commit(plan.projectAfter,selecting:plan.after.primaryID,preservingPlayhead:plan.after.playheadTick,batch:bookmark)
            timelineSession.restore(plan.after,in:project)
        }
    }

    /// The shelf resolves the selected file revision before calling this.
    /// The epoch and sequence identity are captured at the original action.
    func importShelfSound(_ url:URL,epoch:UUID,sequenceID:UUID) async throws {
        try Task.checkCancellation()
        guard isProjectOpen,workspaceEpoch==epoch,activeSequenceID==sequenceID else{throw CancellationError()}
        guard operation==nil,!backgroundRenderActive else{throw SoundShelf.Issue.busy}
        guard SoundShelfStorage.local(url) else{throw SoundShelf.Issue.unavailable}
        var outcome:Result<Void,Error> = .failure(CancellationError())
        await run("Importing media") { [self] in
            do {
                guard isProjectOpen,workspaceEpoch==epoch,activeSequenceID==sequenceID else{throw CancellationError()}
                try await append([url]){source in
                    let copy=try await MediaPipeline.importFile(source)
                    guard !Task.isCancelled,copy.kind == .audio,isProjectOpen,
                          workspaceEpoch==epoch,activeSequenceID==sequenceID else{
                        try? MediaPipeline.discardUncommittedImport(copy)
                        if copy.kind != .audio {throw SoundShelf.Issue.unsupported}
                        throw CancellationError()
                    }
                    return copy
                }
                outcome = .success(())
            }catch{outcome = .failure(error)}
        }
        try outcome.get()
    }

    func importStudioPhoto(_ url: URL, epoch: UUID) async throws {
        guard isProjectOpen, workspaceEpoch == epoch else { throw DeskError.studioDestinationChanged }
        guard operation == nil, !backgroundRenderActive else { throw DeskError.studioDestinationBusy }
        var outcome: Result<Void, Error> = .failure(CancellationError())
        await run("Adding photo") { [self] in
            do {
                try await append([url])
                outcome = .success(())
            } catch { outcome = .failure(error) }
        }
        try outcome.get()
    }

    struct PreparedImport {
        let id = UUID()
        let epoch: UUID
        let assets: [MediaAsset]
    }

    /// Only the explicit Home picker admits first-import auto-opening.
    /// A later edit, Undo/Redo, changed project or inactive app requires
    /// review instead of silently committing to a different destination.
    struct FirstImportIntent {
        let epoch: UUID
        let pristine: Project
    }

    func firstImportIntent() -> FirstImportIntent? {
        guard isProjectOpen, canPrepareImport, !canUndo, !canRedo,
              project == Project() else { return nil }
        return FirstImportIntent(epoch: workspaceEpoch, pristine: project)
    }

    private func permitsFirstImport(_ intent: FirstImportIntent, batchID: UUID) -> Bool {
        var foreground = UIApplication.shared.applicationState == .active
#if DEBUG
        foreground = debugFirstImportForeground ?? foreground
#endif
        return isProjectOpen && workspaceEpoch == intent.epoch && project == intent.pristine &&
        project.clips.isEmpty && project.assets.isEmpty && !canUndo && !canRedo &&
        pendingImport?.id == batchID && scanOperation == nil && !backgroundRenderActive &&
        foreground
    }

    /// The decoder lane owns the copies until preparation completes. Never
    /// retain a stale Project snapshot across a provider read or still encode.
    private func prepareImport<Source>(_ sources: [Source], title: String,
                            firstImport: FirstImportIntent? = nil,
                            importing: @escaping @MainActor (Source) async throws -> MediaAsset) async {
        guard !sources.isEmpty else { return }
        guard sources.count <= ImportBatch.maximumCount else {
            scanNotice = "Select up to 12 items per import."
            return
        }
        guard canPrepareImport else {
            scanNotice = "Finish or dismiss the current import or source scan first."
            return
        }
        var preparedID: UUID?
        await runScan(title) { [self] token, epoch in
            var copied: [MediaAsset] = []
            var retained = false
            defer {
                if !retained {
                    for asset in copied { try? MediaPipeline.discardUncommittedImport(asset) }
                }
            }
            scanStatus = MediaScanProgress(title: title, completed: 0, total: sources.count)
            for source in sources {
                try Task.checkCancellation()
                let asset = try await importing(source)
                copied.append(asset)
                try Task.checkCancellation()
                guard workspaceEpoch == epoch, scanToken == token, isProjectOpen
                else { throw CancellationError() }
                scanStatus = MediaScanProgress(title: title, completed: copied.count, total: sources.count)
            }
            let batch = PreparedImport(epoch: epoch, assets: copied)
            pendingImport = batch
            preparedID = batch.id
            retained = true
        }
        // runScan has released the decoder lane before we enter the
        // existing exclusive commit. A stale/paused admission remains
        // visibly reviewable; no uncommitted file is lost here.
        if !Task.isCancelled, let firstImport, let preparedID,
           operation == nil, permitsFirstImport(firstImport, batchID: preparedID) {
            await applyPreparedImport(expectedID: preparedID, firstImport: firstImport)
        }
    }

    func prepareFiles(_ urls: [URL], firstImport: FirstImportIntent? = nil) async {
        await prepareImport(urls, title: "Preparing media", firstImport: firstImport) { try await MediaPipeline.importFile($0) }
    }

    func preparePhotos(_ items: [PhotosPickerItem], firstImport: FirstImportIntent? = nil) async {
        await prepareImport(items, title: "Preparing Photos", firstImport: firstImport) { item in
            try await Self.importPickedPhotoOrMovie(item)
        }
    }

    func discardPreparedImport() {
        // During the final commit, the exclusive operation retains ownership.
        // closeProject cancels it and releaseClosedProject runs after it exits.
        guard operation == nil, let pending = pendingImport else { return }
        pendingImport = nil
        for asset in pending.assets { try? MediaPipeline.discardUncommittedImport(asset) }
    }

    func applyPreparedImport(expectedID: UUID? = nil, firstImport: FirstImportIntent? = nil) async {
        guard busy == nil, let pending = pendingImport, pending.epoch == workspaceEpoch,
              expectedID == nil || pending.id == expectedID else { return }
        if let firstImport, !permitsFirstImport(firstImport, batchID: pending.id) { return }
        await run("Adding media to timeline") { [self] in
            guard pendingImport?.id == pending.id, pending.epoch == workspaceEpoch,
                  isProjectOpen else { throw CancellationError() }
            if let firstImport, !permitsFirstImport(firstImport, batchID: pending.id) { return }
            let plan = try ImportBatch.append(pending.assets, to: project)
            let current = selectedID
            let position = seekPending ? nil : playheadTick()
            try await commit(plan.project, selecting: current ?? plan.appended.last,
                             preservingPlayhead: current == nil ? nil : position,
                             beforePersist: {
                // Preview preparation suspends; automatic admission must still
                // be valid immediately before draft publication.
                if let firstImport, !self.permitsFirstImport(firstImport, batchID: pending.id) {
                    throw CancellationError() // Retain the prepared batch for explicit review.
                }
            })
            pendingImport = nil // Project now owns the source directories.
            note = "Media added to the timeline. Undo is available."
        }
    }

    private static func importPickedPhotoOrMovie(_ item: PhotosPickerItem) async throws -> MediaAsset {
        guard let type = item.supportedContentTypes.first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) }) else {
            throw DeskError.photosUnavailable
        }
        let file: PickerOwnedFile
        if type.conforms(to: .movie) {
            guard let picked = try await item.loadTransferable(type: PickedMovie.self)
            else { throw DeskError.photosUnavailable }
            file = picked.file
        } else {
            guard let picked = try await item.loadTransferable(type: PickedPhoto.self)
            else { throw DeskError.photosUnavailable }
            file = picked.file
        }
        defer { file.discard() }
        try Task.checkCancellation()
        return try await MediaPipeline.importFile(file.url)
    }

    func importPhotos(_ items: [PhotosPickerItem]) async {
        await run("Importing from Photos") { [self] in
            try await append(items) { item in
                try await Self.importPickedPhotoOrMovie(item)
            }
        }
    }
    func split() async {
        guard !seekPending else {note=DeskError.seekInProgress.localizedDescription;return}
        guard let clip = selection else { return }
        let current = player.currentTime()
        await run("Splitting clip") { [self] in
            let tick = CMTimeConvertScale(current, timescale: Project.timescale, method: .roundHalfAwayFromZero)
            guard tick.isNumeric, tick.value > clip.timelineStartTicks,
                  tick.value < clip.timelineStartTicks + clip.timelineDurationTicks else { throw DeskError.cannotSplit }
            var value = project
            let right = try value.split(clipID: clip.id, atTimelineTick: tick.value)
            try await commit(value, selecting: right)
        }
    }
    func duplicate() async {
        guard let clip = selection else { return }
        await run("Duplicating clip") { [self] in
            var value = project
            let copy = try value.duplicate(clipID: clip.id)
            try await commit(value, selecting: copy)
        }
    }
    func remove() async {
        guard let clip = selection else { return }
        await run("Removing clip") { [self] in
            var value = project
            try value.delete(clipID: clip.id)
            try await commit(value, selecting: nil)
        }
    }
    func moveSelected(_ direction: ClipDirection) async {
        guard let clip = selection else { return }
        await run("Moving clip") { [self] in
            var value = project
            guard try value.moveClip(clip.id, direction: direction) else { return }
            try await commit(value, selecting: clip.id)
        }
    }

    func rippleRemove() async {
        guard let clip = selection else { return }
        await run("Removing clip and closing time") { [self] in
            var value = project
            try value.rippleDelete(clipID: clip.id)
            try await commit(value, selecting: nil)
        }
    }

    func trim(_ clip: Clip, start: Int64, end: Int64, ripple: Bool) async {
        await run("Trimming clip") { [self] in
            guard selection == clip, start >= 0, end > start else { throw DeskError.selectionChanged }
            var value = project
            if ripple {
                if let mask = clip.privacyMask, let asset = asset(clip),
                   !mask.covers(start: start, end: end, assetEnd: asset.durationTicks) {
                    note = "The tracked mask does not cover the restored range. Remove it or retrack before extending."
                    return
                }
                try value.rippleTrim(clipID: clip.id, sourceStartTicks: start, sourceDurationTicks: end - start)
            } else {
                try value.trim(clipID: clip.id, sourceStartTicks: start, sourceDurationTicks: end - start)
            }
            try await commit(value, selecting: clip.id)
        }
    }

    func applyDirectMove(_ plan: DirectMovePlan, placement: DirectMovePlan.Placement, epoch: UUID) async {
        await run("Moving clip") { [self] in
            guard isProjectOpen, workspaceEpoch == epoch, project.clips.contains(plan.clip) else {
                throw DeskError.selectionChanged
            }
            var value = project
            try value.applyDirectMove(plan, placement: placement)
            guard value != project else { return }
            try await commit(value, selecting: plan.clip.id)
        }
    }

    func applyTimelineAction(_ action: TimelineClipAction, clip: Clip, epoch: UUID) async {
        await run("Editing clip") { [self] in
            guard isProjectOpen, workspaceEpoch == epoch, project.clips.contains(clip) else {
                throw DeskError.selectionChanged
            }
            var value = project
            let selected: UUID?
            switch action {
            case .duplicate: selected = try value.duplicate(clipID: clip.id)
            case .delete: try value.delete(clipID: clip.id); selected = nil
            case let .split(tick): selected = try value.split(clipID: clip.id, atTimelineTick: tick)
            case .trim: return
            }
            try await commit(value, selecting: selected)
        }
    }

    func applyDirectTrim(_ plan: DirectTrimPlan, tick: Int64, epoch: UUID) async {
        await run("Trimming clip") { [self] in
            guard isProjectOpen, workspaceEpoch == epoch, selection == plan.clip else {
                throw DeskError.selectionChanged
            }
            var value = project
            try value.applyDirectTrim(plan, at: tick)
            guard value != project else { return }
            try await commit(value, selecting: plan.clip.id)
        }
    }

    func applyVelocity(_ clip: Clip, preset: VelocityPreset) async {
        guard let plan = preset.plan(sourceDuration: clip.sourceDurationTicks) else { return }
        await applyVelocity(clip, plan: plan)
    }

    func applyVelocity(_ clip: Clip, plan: VelocityPlan) async {
        await run("Preparing velocity") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.setVelocityPlan(clipID: clip.id, plan: plan)
            try await commit(value, selecting: clip.id)
        }
    }

    func freezeFrame(_ clip: Clip, duration: Int64) async {
        guard !backgroundRenderActive else { note = "Finish or cancel the background export first."; return }
        await run("Creating freeze frame") { [self] in
            guard selection == clip, let prepared, !seekPending, let at = playheadTick()
            else { throw FreezeFrameError.invalidPosition }
            let source = project
            let result = try await FreezeFrameMedia.create(project: source, selectedClipID: clip.id,
                playhead: at, duration: duration, prepared: prepared)
            do {
                guard project == source, selection == clip else { throw DeskError.selectionChanged }
                try await commit(result.project, selecting: result.clipID)
            } catch {
                try? MediaPipeline.discardUncommittedImport(result.imported)
                throw error
            }
        }
    }

    func playbackSpeed(_ clip: Clip, speed: PlaybackSpeed?) async {
        await run("Changing playback speed") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.setPlaybackSpeed(clipID: clip.id, speed: speed)
            try await commit(value, selecting: clip.id)
        }
    }

    func photoDuration(_ clip: Clip, duration: Int64) async {
        await run("Changing photo duration") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.setPhotoDuration(clipID: clip.id, durationTicks: duration)
            try await commit(value, selecting: clip.id)
        }
    }

    func applyTransition(_ clip:Clip,style:ClipTransition.Style,duration:Int64?,expected:Project,epoch:UUID) async {
        await run("Preparing transition") { [self] in
            guard workspaceEpoch == epoch, project == expected, selection == clip else { throw DeskError.selectionChanged }
            var value=project
            do {try value.setTransition(into:clip.id,durationTicks:duration,style:style)}
            catch {note="Choose adjacent picture clips and a shorter transition.";return}
            try await commit(value,selecting:clip.id)
            if let transition=value.transitions.first(where:{$0.toClipID==clip.id}),
               let window=value.dipWindow(transition) {seek(to:window.start)}
        }
    }

    func setCanvas(width: Int, height: Int) async {
        guard project.canvasWidth != width || project.canvasHeight != height else { return }
        guard CanvasResolution(width: width, height: height) != nil else {
            note = "Select even dimensions within the 8K UHD pixel budget."
            return
        }
        await run("Resizing canvas") { [self] in
            var value = project
            value.canvasWidth = width; value.canvasHeight = height
            try await commit(value, selecting: selectedID)
        }
    }

    func matchSourceCanvas() async {
        guard let clip = selection, let source = asset(clip), source.kind != .audio else {
            note = "Select a video or photo first."
            return
        }
        await run("Reading original dimensions") { [self] in
            let sourceSize = try await SourcePixelGeometry.dimensions(for: source)
            try Task.checkCancellation()
            guard selection == clip, let size = sourceSize,
                  let resolution = CanvasResolution(width: size.width, height: size.height) else {
                note = "The original dimensions are unavailable, odd-sized or exceed the 8K UHD pixel budget. Choose a standard canvas instead."
                return
            }
            var value = project
            value.canvasWidth = resolution.width; value.canvasHeight = resolution.height
            try await commit(value, selecting: clip.id)
        }
    }
    func closeGaps(_ clip: Clip) async {
        await run("Closing gaps") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.closeGaps(on: clip.track)
            try await commit(value, selecting: clip.id)
        }
    }

    func animatePhotos(_ clip: Clip, pattern: SlideshowMotion) async {
        await run("Animate photos") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            let first = try value.animatePhotos(on: clip.track, pattern: pattern)
            try await commit(value, selecting: first ?? clip.id)
        }
    }

    func applyMotion(_ clip: Clip, preset: MotionPreset?) async {
        await run("Applying motion") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.setMotion(clipID: clip.id, preset: preset)
            try await commit(value, selecting: clip.id)
            seek(to: clip.timelineStartTicks)
        }
    }

    func applyCameraCurve(_ clip: Clip, curve: CameraCurve) async {
        await run("Applying camera path") { [self] in
            guard selection == clip else { throw DeskError.selectionChanged }
            var value = project
            try value.setCameraCurve(clipID: clip.id, curve: curve)
            try await commit(value, selecting: clip.id)
            seek(to: clip.timelineStartTicks)
        }
    }

    func studioRequest(for clip: Clip) -> StudioRequest? {
        guard let medium = asset(clip), selection == clip, medium.kind != .audio, !clip.reversed else { return nil }
        pausePreview()
        do {
            let url = try MediaPipeline.mediaURL(for: medium)
            if medium.kind == .image {
                return .timelineSource(clip, url: url)
            }
            guard !seekPending, let tick = playheadTick(),
                  let sourceTick = clip.timeMap?.sourceSample(atTimelineTick: tick) else {
                note = "Move the playhead inside the selected video to edit a source frame."
                return nil
            }
            return .timelineSource(clip, url: url, frameTime: Double(sourceTick) / Double(Project.timescale))
        } catch { note = error.localizedDescription; return nil }
    }

    private func frameEdit(clip: Clip, layout: ClipVisualLayout?, switchToPortrait: Bool,
                           requireSelection: Bool = true) async throws {
        guard !requireSelection || selection == clip,
              let medium = asset(clip), medium.kind != .audio,
              let index = project.clips.firstIndex(where: { $0.id == clip.id })
        else { throw DeskError.selectionChanged }
        guard FramingInteraction.permits(layout:layout,hasMotion:clip.motion != nil) else {
            throw DeskError.motionConflictsWithMultiView
        }
        var value = project
        value.clips[index].visualLayout = layout
        // Switching canvas and framing is one undoable edit, not two.
        if let current = EditingSize(width: value.canvasWidth, height: value.canvasHeight) {
            let output = FramingInteraction.outputCanvas(current: current,
                enteringStack: switchToPortrait && clip.visualLayout?.webcam == nil && layout?.webcam != nil)
            value.canvasWidth = output.width; value.canvasHeight = output.height
        }
        try await commit(value, selecting: clip.id)
    }
    func applyGreenScreen(_ request: GreenScreenRequest, settings: ChromaKeySettings?) async {
        await run("Applying green screen") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind != .audio, !request.clip.reversed else { throw DeskError.selectionChanged }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setChromaKey(clipID: request.clip.id, settings: settings)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applyPrivacyMask(_ request: PrivacyMaskRequest, mask: PrivacyMask?) async {
        await run("Applying privacy mask") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind != .audio, !request.clip.reversed else { throw DeskError.selectionChanged }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setPrivacyMask(clipID: request.clip.id, mask: mask)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applySubjectCutout(_ request:VideoSubjectRequest,url:URL?,background:SubjectBackgroundSelection,epoch:UUID) async->String? {
        var failure:String?=String(localized:"The source changed or the matte could not be applied. The project is unchanged.")
        await run("Applying subject cutout") { [self] in
            var newlyImported:[MediaAsset]=[]
            var retained=false
            defer {if !retained {for asset in newlyImported {try? MediaPipeline.discardUncommittedImport(asset)}}}
            do {
                guard workspaceEpoch==epoch,selection==request.clip,asset(request.clip)==request.asset
                else{throw DeskError.selectionChanged}
                let original=project
                var value=original
                if let url {
                    var imported=try await MediaPipeline.importFile(url)
                    newlyImported.append(imported)
                    guard imported.kind == .video,imported.durationTicks==request.clip.sourceDurationTicks,
                          let matte=SubjectMatte(assetID:imported.id,sourceStartTicks:request.clip.sourceStartTicks,
                                                 sourceDurationTicks:request.clip.sourceDurationTicks)
                    else{throw VideoSubjectMatte.Issue.source}
                    var backgroundID:UUID?
                    var newBackground:MediaAsset?
                    switch background {
                    case .lowerTrack:break
                    case .existing(let id):backgroundID=id
                    case .photos(let item):newBackground=try await Self.importPickedPhotoOrMovie(item)
                    case .file(let file):newBackground=try await MediaPipeline.importFile(file)
                    }
                    if let newBackground {
                        newlyImported.append(newBackground)
                        backgroundID=newBackground.id
                        guard newBackground.kind == .image ||
                            (newBackground.kind == .video && newBackground.durationTicks>=request.clip.timelineDurationTicks)
                        else{throw VideoSubjectMatte.Issue.backgroundTooShort}
                    }
                    try Task.checkCancellation()
                    guard workspaceEpoch==epoch,project==original,selection==request.clip,
                          asset(request.clip)==request.asset else{throw DeskError.selectionChanged}
                    imported.kind = .subjectMatte
                    try value.setSubjectMatte(clipID:request.clip.id,matte:matte,asset:imported,
                                              backgroundID:backgroundID,backgroundAsset:newBackground)
                    try await commit(value,selecting:request.clip.id,preservingPlayhead:playheadTick())
                } else {
                    try value.setSubjectMatte(clipID:request.clip.id,matte:nil)
                    try await commit(value,selecting:request.clip.id,preservingPlayhead:playheadTick())
                }
                retained=true;failure=nil
            } catch {
                if !(error is CancellationError) {failure=error.localizedDescription}
                throw error
            }
        }
        return failure
    }

    func applyCleanPlate(_ request: PrivacyMaskRequest, plate: CleanPlate?) async {
        await run("Applying background repair") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind == .video, !request.clip.reversed else { throw DeskError.selectionChanged }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setCleanPlate(clipID: request.clip.id, plate: plate)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func moveToOverlay() async {
        await run("Placing overlay") { [self] in
            guard let clip = selection, !seekPending, let tick = playheadTick(),
                  asset(clip)?.kind != .audio, !clip.reversed else { throw DeskError.selectionChanged }
            var value = project
            try value.moveVisualToOverlay(clipID: clip.id, at: tick)
            try await commit(value, selecting: clip.id, preservingPlayhead: tick)
        }
    }

    func applyColorGrade(_ request: ColorGradeRequest, grade: ClipColorGrade) async {
        await run("Applying color grade") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind != .audio, !request.clip.reversed
            else { throw DeskError.staleColorGrade }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setColorGrade(clipID: request.clip.id, grade: grade)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applyPictureEffects(_ request: ColorGradeRequest, effects: [TimedPictureEffect]) async {
        await run("Applying video effect") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind != .audio, !request.clip.reversed, request.clip.chromaKey == nil
            else { throw DeskError.selectionChanged }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setPictureEffects(clipID: request.clip.id, effects: effects)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applyQuickGain(_ request: AudioMixRequest, gainPercent: Int) async {
        await run("Changing volume") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset
            else { throw DeskError.staleAudioMix }
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setAudioGain(clipID: request.clip.id, gainPercent: gainPercent)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applyAudioMix(_ request: AudioMixRequest, gainPercent: Int,
                       fadeInTicks: Int64, fadeOutTicks: Int64) async {
        await run("Applying audio mix") { [self] in
            guard selection == request.clip, asset(request.clip) == request.asset,
                  request.asset.kind != .image, !request.clip.reversed
            else { throw DeskError.staleAudioMix }
            // Capture only a settled playhead. If a seek is pending, retain
            // the normal selection-start behavior rather than guessing time.
            let position = seekPending ? nil : playheadTick()
            var value = project
            try value.setAudioEnvelope(clipID: request.clip.id, gainPercent: gainPercent,
                                       fadeInTicks: fadeInTicks, fadeOutTicks: fadeOutTicks)
            try await commit(value, selecting: request.clip.id, preservingPlayhead: position)
        }
    }

    func applyFraming(_ source: ScanSource, layout: ClipVisualLayout?) async {
        await run("Preparing framed clip") { [self] in
            guard cropIsCurrent(source,requireSelection:true) else { throw DeskError.selectionChanged }
            try await frameEdit(clip:source.clip,layout:layout,switchToPortrait:true)
        }
    }

    private func cropIsCurrent(_ source: ScanSource, requireSelection: Bool = false) -> Bool {
        guard isProjectOpen,
              source.framingContext.matches(project:project,epoch:workspaceEpoch,
                                            selected:selection,requireSelection:requireSelection),
              let key = source.key, sourceKey(source.clip, source.asset, wholeFile:true) == key
        else { return false }
        return true
    }

    /// Reading pixels does not lock the timeline. Only an explicit reviewed
    /// edit is serialized with the other project mutations.
    func scanSmartCrop(source: ScanSource) async {
        await runScan("Detecting borders") { [self] token, epoch in
            guard source.asset.kind != .audio, source.epoch == epoch, cropIsCurrent(source)
            else { throw DeskError.invalidFraming }
            pendingCrop = nil
#if DEBUG
            if let snapshot = debugScanSnapshot { await snapshot(source.clip, source.asset) }
#endif
            let region = try await MediaAnalysis.smartCrop(asset: source.asset, clip: source.clip,
                progress: scanProgress(token: token, epoch: epoch))
            try Task.checkCancellation()
            guard cropIsCurrent(source) else { throw DeskError.selectionChanged }
            guard let region, region != .full else {
                scanNotice = "No reliable border crop found in the sampled source. Current framing is unchanged."
                return
            }
            let old = source.clip.visualLayout
            guard let next = ClipVisualLayout(primary: region, webcam: old?.webcam,
                                              cameraFraction: old?.cameraFraction ?? 0.30, extraWindows: old?.extraWindows ?? [])
            else { throw DeskError.invalidFraming }
            guard next != old else {
                scanNotice = "This crop already matches the selected clip."
                return
            }
            pendingCrop = CropReview(source: source, layout: next)
        }
    }

    func takeCropReview() -> CropReview? {
        guard busy == nil, let pending = pendingCrop else { return nil }
        pendingCrop = nil
        guard cropIsCurrent(pending.source) else {
            scanNotice = "The source or canvas changed. Run Smart crop again."
            return nil
        }
        return pending
    }

    func clearCropReview() { pendingCrop = nil }

    func applyReviewedCrop(_ request: CropReview, layout: ClipVisualLayout?) async {
        await run("Applying reviewed crop") { [self] in
            guard cropIsCurrent(request.source) else { throw DeskError.selectionChanged }
            // Selecting another clip while the scan or review ran must not
            // redirect the approved action. The verified source is the target.
            try await frameEdit(clip: request.source.clip, layout: layout,
                                switchToPortrait: true, requireSelection: false)
            if let layout, layout != request.source.clip.visualLayout {
                note = "Border crop applied to the reviewed source. Undo is available."
            }
        }
    }
    func scanHighlights(profile: EditingProfile = .highlights, source: ScanSource) async {
        let title: String
        switch profile {
        case .highlights: title = "Finding quick highlights"
        case .motionPicks: title = "Finding visually active shots"
        case .gameEvents: title = "Finding game events"
        case .removeSilence: title = "Finding quiet gaps"
        }
        await runScan(title) { [self] token, epoch in
            let clip = source.clip, medium = source.asset
            guard source.epoch == epoch, medium.kind == .video, !clip.reversed,
                  reviewIsCurrent(clip, medium, source.key),
                  source.canvasWidth == project.canvasWidth, source.canvasHeight == project.canvasHeight
            else { throw DeskError.invalidHighlightSource }
            guard clip.playbackSpeed == nil, clip.velocityPlan == nil else {
                scanNotice = "Find highlights before changing speed, or reset the selected clip to 1× first."
                return
            }
            activeScanProfile = profile
            pendingHighlights = nil
            defer { activeScanProfile = nil }
            let initialPinOffset = source.pinOffset
            guard let key = source.key else { throw DeskError.staleHighlights }
#if DEBUG
            if let snapshot = debugScanSnapshot { await snapshot(clip, medium) }
#endif
            let result = try await HighlightScan.suggest(asset: medium, clip: clip, profile: profile,
                                                         progress: scanProgress(token: token, epoch: epoch))
            try Task.checkCancellation()
            guard workspaceEpoch == epoch, reviewIsCurrent(clip, medium, key),
                  source.canvasWidth == project.canvasWidth, source.canvasHeight == project.canvasHeight
            else { throw DeskError.staleHighlights }
            let detail = "Audio windows: \(result.audioCount) · Motion windows: \(result.motionCount) · Text windows: \(result.textCount)." +
                (result.sensitiveFallback ? " Sensitive dual-cue candidates; review before keeping." : "")
            let scanSummary: String
            if profile == .gameEvents {
                scanSummary = "\n" + (result.cacheHit ? "Reused sound/motion evidence" : "Fresh sound/motion scan") +
                    " · Fresh on-device text scan · \(result.observationCount) total observations."
            } else if profile == .motionPicks {
                scanSummary = "\n" + (result.cacheHit ? "Reused visual evidence" : "Fresh visual-only scan") +
                    " · \(result.observationCount) observations. Audio and OCR not analyzed."
            } else {
                scanSummary = "\n" + (result.cacheHit ? "Reused local evidence" : "Fresh local scan") +
                    " · \(result.observationCount) observations."
            }
            if result.suggestions.isEmpty && profile != .motionPicks {
                let explanation: String
                switch profile {
                case .highlights:
                    explanation = "No reliable moments with matching cues in the selected clip. Try Motion picks for silent or visually active footage. Your timeline is unchanged."
                case .motionPicks:
                    explanation = "No repeated measured motion was found. You can still select a shot manually."
                case .removeSilence:
                    explanation = "No safely shortened edit was proposed. Quiet, fully unknown or wholly silent recordings may be kept unchanged. Your timeline is untouched."
                case .gameEvents:
                    explanation = "No game-event candidates met both a newly recognized event phrase and a sound or motion cue. Brief events or unsupported wording may be missed. This does not mean no kills or wins occurred. Your timeline is unchanged."
                }
                scanNotice = explanation + scanSummary + "\n" + detail
                return
            }
            guard let request = HighlightReviewRequest(original: clip, asset: medium, project: project,
                                                       suggestions: result.suggestions, profile: profile,
                                                       cacheHit: result.cacheHit, observationCount: result.observationCount,
                                                       evidenceDetail: detail, preferredPinOffset: initialPinOffset,
                                                       sourceKey: key) else {
                scanNotice = "The proposed edit could not be represented safely. Your source and timeline remain unchanged." + scanSummary
                return
            }
            pendingHighlights = request
        }
    }

    func appendHighlights(_ request: HighlightReviewRequest, ids: [UUID]) async {
        let pacing = request.profile == .removeSilence
        await run(pacing ? "Appending shorter edit" : "Appending highlight clips") { [self] in
            guard reviewIsCurrent(request.original, request.asset, request.sourceKey),
                  project.canvasWidth == request.canvasWidth, project.canvasHeight == request.canvasHeight
            else { throw DeskError.staleHighlights }
            let accepted = Set(ids)
            let cuts = request.candidates.filter { accepted.contains($0.id) }
                .sorted { $0.sourceStartTicks < $1.sourceStartTicks }
            guard !cuts.isEmpty, accepted.count == ids.count, cuts.count == accepted.count
            else { throw DeskError.staleHighlights }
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
    func autoCaptions(localeIdentifier: String, source: ScanSource) async {
        await runScan("Generating on-device captions") { [self] _, epoch in
            let clip = source.clip, medium = source.asset
            guard source.epoch == epoch, medium.kind != .image, !clip.reversed,
                  reviewIsCurrent(clip, medium, source.key)
            else { throw DeskError.invalidCaptionSource }
            transcribingCaptions = true
            pendingCaptions = nil
            defer { transcribingCaptions = false }
            guard let key = source.key else { throw DeskError.staleCaptionReview }
            let cues = try await SpeechTranscriber.transcribe(asset: medium, clip: clip,
                                                              localeIdentifier: localeIdentifier)
            try Task.checkCancellation()
            guard workspaceEpoch == epoch, reviewIsCurrent(clip, medium, key) else { throw DeskError.staleCaptionReview }
            guard !cues.isEmpty else {
                scanNotice = "No speech captions were recognized on this device. Existing captions and clips remain unchanged."
                return
            }
            pendingCaptions = CaptionReviewRequest(original: clip, asset: medium, cues: cues,
                                                  localeIdentifier: localeIdentifier, sourceKey: key)
        }
    }

    func applyCaptions(_ request: CaptionReviewRequest, cues: [CaptionCue]) async {
        await run("Saving caption edits") { [self] in
            guard reviewIsCurrent(request.original, request.asset, request.sourceKey)
            else { throw DeskError.staleCaptionReview }
            var value = project
            try value.replaceCaptions(assetID: request.original.assetID,
                                      sourceStartTicks: request.original.sourceStartTicks,
                                      sourceDurationTicks: request.original.sourceDurationTicks,
                                      with: cues)
            try await commit(value, selecting: request.original.id)
            note = "Captions saved for this source range. Choose a preview style, then export a captioned MP4, a clean MP4, or a separate SRT file."
        }
    }

    func exportCaptions() async {
        await run("Preparing subtitle file") { [self] in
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
    /// XCUITest explicitly creates a separate disposable workspace. The
    /// gesture test interacts with the mounted editor, not model callbacks.
    func debugInstallGestureFixture(usePhoto: Bool = false) async throws {
        closeProject()
        await newProject(persistEmpty: false)
        guard isProjectOpen, projectID != WorkspaceProjects.legacyID else { throw DeskError.empty }
        let fixture: URL
        if usePhoto {
            // The dock test needs a mounted multi-lane editor, not a video
            // encoder startup. Import a real, small local photo instead.
            fixture = FileManager.default.temporaryDirectory.appendingPathComponent("angel-dock-" + UUID().uuidString + ".png")
            try DebugRenderSmoke.fixture(to:fixture)
        } else {
            fixture = try await DemoFixture.make()
        }
        defer { try? FileManager.default.removeItem(at: fixture) }
        let asset = try await MediaPipeline.importFile(fixture)
        var keepAsset = false
        defer { if !keepAsset { try? MediaPipeline.discardUncommittedImport(asset) } }
        guard asset.durationTicks >= 1800 else { throw DeskError.empty }
        let grade=ProcessInfo.processInfo.arguments.contains("--angel-adjustment-demo")
            ? ClipColorGrade(exposureQuarterStops:1,contrastPercent:100,saturationPercent:100,warmthPercent:0)
            : nil
        let a = Clip(id: UUID(uuidString: "80000000-0000-0000-0000-000000000001")!,
                     assetID: asset.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 600,
                     colorGrade:grade)
        let b = Clip(id: UUID(uuidString: "80000000-0000-0000-0000-000000000002")!,
                     assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        let c = Clip(id: UUID(uuidString: "80000000-0000-0000-0000-000000000003")!,
                     assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 2400, track: 2)
        let base = Project(assets: [asset], clips: [a, b, c], canvasWidth: 320, canvasHeight: 180)
        try await replace(base, selecting: a.id)
        setHistory(try ProjectDocumentHistory(ProjectDocument(legacy: base), capacity: 30))
        keepAsset = true
    }

    /// Hold the actual shipping recovery task for a mounted regression.
    /// The authored item, notification path and cancellation remain real;
    /// only the private render's start is delayed in this disposable fixture.
    func debugHoldPreviewRepairForUITest() async throws {
        cancelCompatiblePreview()
        await compatibilityTask?.value
        guard let prepared, MediaPipeline.canRenderCompatiblePreview(prepared),
              isProjectOpen, operation == nil else { throw DeskError.selectionChanged }
        debugCompatibilityBarrier = {
            try? await Task.sleep(nanoseconds: 300_000_000_000)
        }
        let item = prepared.makePlayerItem()
        installPreviewItem(item)
        // Exercise the unchanged item-scoped native notification observer.
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
    }

    func debugDirectTimeline() async throws -> String {
        let test = CutDesk(recordsLastProject: false)
        await test.newProject(persistEmpty: false)
        guard test.isProjectOpen else { throw DeskError.empty }
        let id = test.projectID
        let fixture = try await DemoFixture.make()
        defer {
            let assets = test.project.assets
            test.closeProject()
            try? WorkspaceProjects.remove(id)
            for asset in assets { try? MediaPipeline.discardUncommittedImport(asset) }
            try? FileManager.default.removeItem(at: fixture)
        }
        let asset = try await MediaPipeline.importFile(fixture)
        let url = try MediaPipeline.mediaURL(for: asset)
        let source = try Data(contentsOf: url)
        guard asset.durationTicks >= 1800 else { throw DeskError.empty }
        let a = Clip(assetID: asset.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 600)
        let b = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1500)
        let c = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 2400, track: 2)
        let base = Project(assets: [asset], clips: [a, b, c], canvasWidth: 320, canvasHeight: 180)
        try await test.replace(base, selecting: a.id)
        test.setHistory(try ProjectDocumentHistory(ProjectDocument(legacy: base), capacity: 30))
        guard let trim = DirectTrimPlan(project: base, clipID: a.id, edge: .trailing),
              trim.resolve(proposed: 1495, pointsPerTick: 1).tick == 1500 else { throw DeskError.cannotSplit }
        await test.applyDirectTrim(trim, tick: 1500, epoch: test.workspaceEpoch)
        let extended = test.project
        guard test.selection?.sourceDurationTicks == 900, extended.clips.contains(b),
              extended.clips.contains(c), test.canUndo, test.player.currentItem != nil,
              let move = DirectMovePlan(project: extended, clipID: a.id),
              let destination = move.placement(start: 1496, track: 2, pointsPerTick: 1),
              destination.start == 1500, destination.magnet else { throw DeskError.selectionChanged }
        await test.applyDirectMove(move, placement: destination, epoch: test.workspaceEpoch)
        guard test.selection?.track == 2, test.selection?.timelineStartTicks == 1500,
              test.project.clips.contains(b), test.project.clips.contains(c),
              test.player.currentItem != nil else { throw DeskError.selectionChanged }
        await test.undo(false)
        guard test.project == extended else { throw DeskError.selectionChanged }
        await test.undo(false)
        guard test.project == base, !test.canUndo else { throw DeskError.selectionChanged }
        await test.applyDirectTrim(trim, tick: 1500, epoch: UUID())
        guard test.project == base, try Data(contentsOf: url) == source else { throw DeskError.selectionChanged }
        return "DIRECT_TIMELINE_V1: actual H264 source, anchored trim to exact adjacent edge, move across lanes into a gap, two independent Undo steps, stale project epoch rejected, original bytes unchanged."
    }

    func debugCreatorShelfHost() async throws -> String {
        let test=CutDesk(recordsLastProject:false)
        await test.newProject(persistEmpty:false)
        guard let first=test.activeSequenceID,test.isProjectOpen else{throw DeskError.empty}
        let documentID=test.projectID,oldEpoch=test.workspaceEpoch
        let source=try DemoFixture.makeAudio()
        let bytes=try Data(contentsOf:source)
        let scratch=FileManager.default.temporaryDirectory.appendingPathComponent("Angel-Creator-Host-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:scratch,withIntermediateDirectories:false)
        let shelf=SoundShelfStore(root:scratch.appendingPathComponent("Library",isDirectory:true))
        var owned:[MediaAsset]=[]
        defer{
            test.closeProject()
            try? WorkspaceProjects.remove(documentID)
            for asset in owned{try? MediaPipeline.discardUncommittedImport(asset)}
            try? FileManager.default.removeItem(at:scratch)
            DemoFixture.discardAudio(at:source)
        }
        let duplicate=scratch.appendingPathComponent("Same bytes.wav")
        let invalid=scratch.appendingPathComponent("Not audio.wav")
        try bytes.write(to:duplicate,options:.withoutOverwriting)
        try Data("Invalid audio".utf8).write(to:invalid,options:.withoutOverwriting)
        let batchReceipt=try await shelf.addBatch([source,duplicate,invalid])
        let libraryItems=try await shelf.list()
        guard batchReceipt.results == [.added,.duplicate,.failed],
              batchReceipt.remaining==0,batchReceipt.failureReasons==[2:.unsupported],libraryItems.count==1,let item=libraryItems.first,
              try Data(contentsOf:source)==bytes,try Data(contentsOf:duplicate)==bytes
        else{throw DeskError.selectionChanged}
        let cancelShelf=SoundShelfStore(root:scratch.appendingPathComponent("Cancelled library",isDirectory:true))
        let cancelled=try await cancelShelf.addBatch([source,duplicate]) { progress in
            if progress.completed==1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let cancelItems=try await cancelShelf.list()
        guard cancelled.results == [.added],cancelled.remaining==1,cancelItems.count==1,
              try Data(contentsOf:try await cancelShelf.url(for:cancelItems[0]))==bytes
        else{throw DeskError.selectionChanged}
        let verifiedURL=try await shelf.url(for:item)
        try await debugPlaylistPreferences(shelf: shelf, first: item, bytes: bytes, scratch: scratch)
        await test.createSequence(title:"Second edit")
        guard let second=test.activeSequenceID,second != first,
              let before=test.sequenceDocument,test.workspaceEpoch != oldEpoch else{throw DeskError.selectionChanged}
        do{
            try await test.importShelfSound(verifiedURL,epoch:oldEpoch,sequenceID:first)
            throw DeskError.selectionChanged
        }catch is CancellationError{}
        guard test.sequenceDocument==before,test.project.clips.isEmpty else{throw DeskError.selectionChanged}
        try await test.importShelfSound(verifiedURL,epoch:test.workspaceEpoch,sequenceID:second)
        owned=test.project.assets
        guard let audio=owned.first,owned.count==1,audio.kind == .audio,
              test.project.clips.count==1,test.player.currentItem != nil,
              try Data(contentsOf:MediaPipeline.mediaURL(for:audio))==bytes,
              try MediaPipeline.mediaURL(for:audio) != verifiedURL,
              let inserted=test.sequenceDocument else{throw DeskError.selectionChanged}
        await test.undo(false)
        guard test.sequenceDocument==before,test.project.clips.isEmpty else{throw DeskError.selectionChanged}
        await test.undo(true)
        guard test.sequenceDocument==inserted,test.project.clips.count==1 else{throw DeskError.selectionChanged}
        try await shelf.remove(item)
        test.closeProject()
        await test.openProject(documentID)
        guard test.sequenceDocument==inserted,test.player.currentItem != nil,
              try Data(contentsOf:MediaPipeline.mediaURL(for:audio))==bytes else{throw DeskError.selectionChanged}

        // Actual batch commit, one history edge, with the original sequence
        // identity and selection bookmarks, not the standalone fixture host.
        await test.duplicate()
        for _ in 0..<100 where test.seekPending {try await Task.sleep(for:.milliseconds(20))}
        guard !test.seekPending,let primary=test.project.clips.first,
              test.project.clips.count==2 else{throw DeskError.selectionChanged}
        let groupBefore=test.project
        let selection=TimelineSelection(ids:Set(groupBefore.clips.map(\.id)),primaryID:primary.id,playheadTick:primary.timelineStartTicks)
        test.timelineSession.restore(selection,in:groupBefore)
        let plan=try TimelineBatchEditPlan(project:groupBefore,selection:selection,action:.duplicate)
        await test.applyCreatorBatch(plan,epoch:test.workspaceEpoch,sequenceID:second)
        guard test.project==plan.projectAfter,test.timelineSession.selectedIDs==plan.after.ids else{throw DeskError.selectionChanged}
        await test.undo(false)
        guard test.project==groupBefore,test.timelineSession.selectedIDs==selection.ids else{throw DeskError.selectionChanged}
        await test.undo(true)
        guard test.project==plan.projectAfter,test.timelineSession.selectedIDs==plan.after.ids else{throw DeskError.selectionChanged}
        return "SOUND_SHELF_BATCH_IMPORT_V1: three selected local files, one atomic WAV copy, one duplicate, one invalid, zero unprocessed; cancellation retained one committed copy and skipped the next; original bytes unchanged. | SOUND_PLAYLISTS_V1: actual independent local WAVs, persistent ordered playlist references reloaded, stale preference write refused, missing sound skipped, playlist deletion kept original and remaining library sound. | SOUND_PLAYLIST_BULK_V1: actual two owned WAV references appended in one persistent metadata edit, preserved prior order, skipped existing reference, refused stale displayed membership, removal kept catalogue intact. | SOUND_PLAYLIST_ADMISSION_V1: actual captured two WAVs, deleted second before commit, refused both new playlist and new append without any preference write, refreshed approval added remaining WAV and kept historical reference. | SOUND_PLAYLIST_PLAYBACK_V1: two real WAV natural finishes, exact completion tickets, ordered advance, end stop, no completion after pause, automatic continuation refused while another explicit player owns playback. | SOUND_PLAYLIST_COMPLETION_V1: real natural finish held behind a benign catalogue refresh, actual favorite write and list reload, one exact-ticket drain; next real sound completed. | SOUND_SHELF_HOST_V1: stale same-document sequence insertion refused, one independent project audio copy, Undo/Redo, reopened after shelf removal. | CREATOR_BATCH_HOST_V1: production duplicate group and exact sequence-scoped selection Undo/Redo."
    }

    private func debugPlaylistPreferences(shelf: SoundShelfStore, first: SoundShelf.Item,
                                          bytes: Data, scratch: URL) async throws {
        // Use an isolated preferences domain and a second valid WAV with a
        // different PCM byte. Never read or modify the user's preferences.
        let suite = "Angel-Playlist-Smoke-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw DeskError.selectionChanged }
        defer { defaults.removePersistentDomain(forName: suite) }
        guard bytes.count > 48 else { throw DeskError.selectionChanged }
        var variant = bytes; variant[48] ^= 1
        let source = scratch.appendingPathComponent("Playlist variant.wav")
        try variant.write(to: source, options: .withoutOverwriting)
        let second = try await shelf.add(source, title: "Playlist variant")
        let playlist = UUID()
        let original = try SoundPlaylistPreferences.update(Data(), defaults: defaults) {
            _ = try $0.create(name: "Drive", id: playlist, members: [first.id, second.id])
        }
        let edited = try SoundPlaylistPreferences.update(original, defaults: defaults) {
            try $0.move(in: playlist, from: IndexSet(integer: 1), to: 0)
        }
        guard let reopened = UserDefaults(suiteName: suite),
              let stored = reopened.data(forKey: SoundPlaylistPreferences.key),
              stored == edited else { throw DeskError.selectionChanged }
        let book = try SoundPlaylistPreferences.decode(stored)
        let available = try await shelf.list()
        guard book.ordered(available, in: playlist).map(\.id) == [second.id, first.id],
              try Data(contentsOf: try await shelf.url(for:first)) == bytes,
              try Data(contentsOf: try await shelf.url(for:second)) == variant else { throw DeskError.selectionChanged }
        do {
            _ = try SoundPlaylistPreferences.update(original, defaults: reopened) { try $0.delete(playlist) }
            throw DeskError.selectionChanged
        } catch SoundShelf.Issue.stale {}
        guard reopened.data(forKey: SoundPlaylistPreferences.key) == edited else { throw DeskError.selectionChanged }
        // Bulk append preserves existing order and admits the captured
        // visible selection in a single preference transaction.
        let bulk=UUID()
        let bulkBase=try SoundPlaylistPreferences.update(edited,defaults:reopened) {
            _=try $0.create(name:"Bulk review",id:bulk,members:[second.id])
        }
        let bulkSaved=try SoundPlaylistPreferences.update(bulkBase,defaults:reopened) { next in
            guard try next.appendMembers([first.id,second.id],in:bulk,expectedMembers:[second.id])==1 else { throw DeskError.selectionChanged }
        }
        guard let bulkData=UserDefaults(suiteName:suite)?.data(forKey:SoundPlaylistPreferences.key),bulkData==bulkSaved,
              try SoundPlaylistPreferences.decode(bulkData).ordered(available,in:bulk).map(\.id)==[second.id,first.id] else { throw DeskError.selectionChanged }
        do {
            _=try SoundPlaylistPreferences.update(bulkSaved,defaults:reopened) {
                _=try $0.appendMembers([first.id],in:bulk,expectedMembers:[second.id])
            }
            throw DeskError.selectionChanged
        } catch SoundShelf.Issue.stale {}
        let backToExisting=try SoundPlaylistPreferences.update(bulkSaved,defaults:reopened) {try $0.delete(bulk)}
        guard backToExisting==edited,try await shelf.list()==available else { throw DeskError.selectionChanged }
        try await debugPlaylistPlayback(shelf: shelf, first: first, second: second, playlist: playlist)
        let currentRows = try await shelf.list()
        guard let currentSecond = currentRows.first(where: { $0.id == second.id })
        else { throw DeskError.selectionChanged }
        try await shelf.remove(currentSecond)
        let remaining = try await shelf.list()
        guard book.ordered(remaining, in: playlist).map(\.id) == [first.id],
              book[playlist]?.members == [second.id, first.id] else { throw DeskError.selectionChanged }
        // The captured bulk selection still includes a WAV deleted by a
        // different library window. Refuse both create and new append before
        // modifying preferences. Existing historical references stay intact.
        let staleCapture=[first.id,second.id], freshID=UUID()
        do {
            _=try await shelf.commitPlaylistAddition { available in
                try SoundPlaylistPreferences.update(edited,defaults:reopened,availableSoundIDs:available) {
                    _=try $0.create(name:"Stale bulk",id:freshID,members:staleCapture)
                }
            }
            throw DeskError.selectionChanged
        } catch SoundShelf.Issue.unavailable {}
        guard reopened.data(forKey:SoundPlaylistPreferences.key)==edited else { throw DeskError.selectionChanged }
        let empty=try SoundPlaylistPreferences.update(edited,defaults:reopened) {
            _=try $0.create(name:"Refreshed bulk",id:freshID)
        }
        do {
            _=try await shelf.commitPlaylistAddition { available in
                try SoundPlaylistPreferences.update(empty,defaults:reopened,availableSoundIDs:available) {
                    _=try $0.appendMembers(staleCapture,in:freshID,expectedMembers:[])
                }
            }
            throw DeskError.selectionChanged
        } catch SoundShelf.Issue.unavailable {}
        guard reopened.data(forKey:SoundPlaylistPreferences.key)==empty else { throw DeskError.selectionChanged }
        let refreshed=try await shelf.commitPlaylistAddition { available in
            try SoundPlaylistPreferences.update(empty,defaults:reopened,availableSoundIDs:available) {
                _=try $0.appendMembers([first.id],in:freshID,expectedMembers:[])
            }
        }
        let refreshedBook=try SoundPlaylistPreferences.decode(refreshed)
        guard refreshedBook[freshID]?.members==[first.id],refreshedBook[playlist]?.members==[second.id,first.id] else { throw DeskError.selectionChanged }
        let reset=try SoundPlaylistPreferences.update(refreshed,defaults:reopened) {try $0.delete(freshID)}
        guard reset==edited else { throw DeskError.selectionChanged }
        let deleted = try SoundPlaylistPreferences.update(edited, defaults: reopened) { try $0.delete(playlist) }
        guard try SoundPlaylistPreferences.decode(deleted).playlists.isEmpty,
              try await shelf.list() == [first],
              try Data(contentsOf: try await shelf.url(for:first)) == bytes,
              try Data(contentsOf: source) == variant else { throw DeskError.selectionChanged }
        let corrupt = Data([0])
        reopened.set(corrupt, forKey: SoundPlaylistPreferences.key)
        do {
            _ = try SoundPlaylistPreferences.update(corrupt, defaults: reopened) { _ = try $0.create(name: "Unexpected") }
            throw DeskError.selectionChanged
        } catch SoundShelf.Issue.corrupt {}
        guard reopened.data(forKey: SoundPlaylistPreferences.key) == corrupt else { throw DeskError.selectionChanged }
    }

    private func debugPlaylistPlayback(shelf: SoundShelfStore, first: SoundShelf.Item,
                                       second: SoundShelf.Item, playlist: UUID) async throws {
        let a = try await shelf.url(for: first), b = try await shelf.url(for: second)
        let ids = [first.id, second.id]
        guard var run = SoundPlaylistPlayback(playlistID: playlist, membership: ids, order: ids) else {
            throw DeskError.selectionChanged
        }
        let player = SoundShelfPlayer()
        let other = SoundShelfPlayer()
        defer { player.stop(); other.stop() }
        let firstTicket = run.ticket
        // Explicit barrier: the favorite request exists before playback, and
        // cannot finish until the actual decoder completion has been admitted.
        let (refresh, releaseRefresh) = AsyncStream<Void>.makeStream()
        let favoriteWork = Task { @MainActor in
            for await _ in refresh {
                try Task.checkCancellation()
                return try await shelf.update(second, title: second.title, tags: second.tags, favorite: !second.favorite)
            }
            throw CancellationError()
        }
        defer { releaseRefresh.finish(); favoriteWork.cancel() }
        try player.play(a, id: first.id, title: first.title, at: max(0, first.duration - 0.3), ticket: firstTicket)
        for _ in 0..<120 where player.finishedTicket != firstTicket {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard player.finishedTicket == firstTicket, !player.isPlaying else { throw DeskError.selectionChanged }
        // Model the exact benign catalogue admission across the real decoder
        // finish, then perform a genuine favorite write and list reload.
        var gate = SoundPlaylistCompletionGate()
        guard gate.receive(firstTicket, current: run.ticket, permitted: true, work: .catalogue) == .wait,
              gate.drain(current: run.ticket, permitted: true, work: .catalogue) == .wait
        else { throw DeskError.selectionChanged }
        releaseRefresh.yield(())
        releaseRefresh.finish()
        let updated = try await favoriteWork.value
        let catalogue = try await shelf.list()
        guard catalogue.contains(updated),
              gate.drain(current: run.ticket, permitted: true, work: .idle) == .advance(firstTicket),
              gate.drain(current: run.ticket, permitted: true, work: .idle) == .ignore,
              let next = run.move(.forward, after: firstTicket, membership: ids, available: Set(catalogue.map(\.id))),
              next.soundID == second.id else { throw DeskError.selectionChanged }
        _ = try await shelf.update(updated, title: updated.title, tags: updated.tags, favorite: second.favorite)
        // The outer fixture removes by the current record after the metadata edits.

        // A competing explicit play must never be displaced by automatic
        // continuation after the first track's successful natural finish.
        try other.play(a, id: first.id, title: first.title)
        do {
            try player.play(b, id: second.id, title: second.title, ticket: next, continuationOnly: true)
            throw DeskError.selectionChanged
        } catch {
            guard other.isPlaying, player.id != second.id else { throw DeskError.selectionChanged }
        }
        other.stop()
        try player.play(b, id: second.id, title: second.title, at: max(0, second.duration - 0.3),
                        ticket: next, continuationOnly: true)
        for _ in 0..<120 where player.finishedTicket != next {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard player.finishedTicket == next, !player.isPlaying,
              run.move(.forward, after: next, membership: ids, available: Set(ids)) == nil
        else { throw DeskError.selectionChanged }

        // Pausing ahead of the terminal sample must not emit a finish ticket.
        guard let paused = SoundPlaylistPlayback(playlistID: playlist, membership: ids, order: ids) else {
            throw DeskError.selectionChanged
        }
        try player.play(a, id: first.id, title: first.title, at: max(0, first.duration - 0.8), ticket: paused.ticket)
        player.pause()
        try await Task.sleep(for: .milliseconds(950))
        guard player.finishedTicket == nil, !player.isPlaying else { throw DeskError.selectionChanged }
    }

    func debugSequenceWorkspace() async throws -> String {
        let test = CutDesk(recordsLastProject: false)
        await test.newProject(persistEmpty: false)
        guard test.isProjectOpen else { throw DeskError.empty }
        let id = test.projectID
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("angel-sequence-" + UUID().uuidString + ".png")
        var owned: [MediaAsset] = []
        defer {
            test.closeProject()
            try? WorkspaceProjects.remove(id)
            for asset in owned { try? MediaPipeline.discardUncommittedImport(asset) }
            try? FileManager.default.removeItem(at: fixture)
        }
        try DebugRenderSmoke.fixture(to: fixture)
        await test.importFiles([fixture])
        await test.setCanvas(width: 320, height: 180)
        owned = test.project.assets
        guard let source = owned.first, let first = test.activeSequenceID,
              test.project.clips.count == 1, test.player.currentItem != nil else { throw DeskError.empty }
        let baseline = test.project
        let original = try Data(contentsOf: MediaPipeline.mediaURL(for: source))
        let epoch = test.workspaceEpoch
        let firstSnapshot = try test.captureBackgroundMovie()
        await test.createSequence(title: "Wide edit")
        guard let second = test.activeSequenceID, second != first, test.sequences.count == 2,
              test.project.clips.isEmpty, test.project.assets == owned, test.workspaceEpoch != epoch,
              !test.matchesBackgroundMovie(firstSnapshot) else { throw DeskError.selectionChanged }
        // Old async media picker callbacks cannot add to a newly selected timeline.
        await test.addExistingAsset(source.id, epoch: epoch)
        guard test.project.clips.isEmpty else { throw DeskError.selectionChanged }
        await test.addExistingAsset(source.id, epoch: test.workspaceEpoch)
        await test.setCanvas(width: 640, height: 360)
        let wide = test.project
        guard wide.clips.count == 1, wide.assets == owned, wide.canvasWidth == 640,
              test.player.currentItem != nil else { throw DeskError.selectionChanged }
        let secondSnapshot = try test.captureBackgroundMovie()
        await test.selectSequence(first)
        guard test.project == baseline, test.matchesBackgroundMovie(firstSnapshot),
              !test.matchesBackgroundMovie(secondSnapshot),
              test.undoImpact == .sequence(id: second, title: "Wide edit") else { throw DeskError.selectionChanged }
        // Real commands while A is being viewed must affect B, not A, and
        // reveal the actual target to the user instead of appearing dead.
        await test.undo(false)
        guard test.activeSequenceID == first, test.project == baseline,
              let undone = try test.sequenceDocument?.project(sequenceID: second),
              undone.canvasWidth == baseline.canvasWidth, undone.clips.count == 1,
              test.redoImpact == .sequence(id: second, title: "Wide edit"),
              test.note?.contains("Wide edit") == true else { throw DeskError.selectionChanged }
        await test.undo(true)
        guard test.activeSequenceID == first, test.project == baseline,
              try test.sequenceDocument?.project(sequenceID: second) == wide,
              test.note?.contains("Wide edit") == true else { throw DeskError.selectionChanged }
        await test.selectSequence(second)
        guard test.project == wide else { throw DeskError.selectionChanged }
        let doc = try WorkspaceProjects.readDocument(id)
        test.closeProject()
        await test.openProject(id)
        guard test.sequenceDocument == doc, test.activeSequenceID == second, test.project == wide,
              try Data(contentsOf: MediaPipeline.mediaURL(for: source)) == original else { throw DeskError.selectionChanged }
        return "SEQUENCE_WORKSPACE_V1: actual imported photo shared by two independent canvases, stale epoch ignored, native player rebuilt, sequence-specific export snapshots, history and persisted reopen intact. | CROSS_SEQUENCE_HISTORY_V1: undo/redo B while viewing A states target, A unchanged."
    }

    func debugBackgroundScan() async throws -> String {
        guard let a = project.clips.first(where: { asset($0)?.kind == .video }),
              let b = project.clips.first(where: { $0.id != a.id }),
              let source = asset(a) else { throw DeskError.empty }
        let before = project
        choose(a)
        guard let captured = captureScanSource() else { throw DeskError.invalidHighlightSource }
        var observed = false
        debugScanSnapshot = { [self] clip, medium in
            // Yield once so the real scan task is in flight. Do not rely on
            // a 5 ms polling loop observing a possibly instantaneous cache hit.
            await Task.yield()
            observed = busy == nil && scanStatus != nil && pendingHighlights == nil &&
                selectedID == a.id && clip == a && medium == source
            if observed { choose(b) }
        }
        defer { debugScanSnapshot = nil }
        await scanHighlights(profile: .motionPicks, source: captured)
        func failure(_ stage: String) -> NSError {
            NSError(domain: "Angel.BackgroundScanSmoke", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: stage + "; notice=" + (scanNotice ?? "none")])
        }
        guard observed else { throw failure("Immutable source snapshot or active scan missing") }
        guard selectedID == b.id, project == before else { throw failure("Selection or project changed unexpectedly") }
        guard pendingHighlights?.original == a, highlightReview == nil, scanStatus == nil
        else { throw failure("Pending result missing, automatically presented, or not finished") }
        reviewHighlights()
        guard highlightReview?.original == a, selectedID == b.id
        else { throw failure("Explicit review failed or selected a different source") }
        highlightReview = nil
        return "Real local motion scan captured source A, selected B while active, decoded A and left the project unchanged; result stayed pending until explicit Review."
    }

    /// Verify the actual Projects admission path on a disposable draft. A
    /// prior preflight cannot authorize a renamed or changed draft.
    func debugBackupCheckHost() async throws -> String {
        let test=CutDesk(recordsLastProject:false)
        await test.newProject(persistEmpty:false)
        guard test.isProjectOpen,let first=test.activeSequenceID else{throw DeskError.empty}
        let id=test.projectID
        let fixture=FileManager.default.temporaryDirectory.appendingPathComponent("angel-backup-check-"+UUID().uuidString+".png")
        var assets:[MediaAsset]=[],restoredAssets:[MediaAsset]=[]
        var restoredID:String?
        defer {
            test.closeProject()
            if (try? WorkspaceProjects.remove(id)) != nil {for asset in assets{try? MediaPipeline.discardUncommittedImport(asset)}}
            if let restoredID,(try? WorkspaceProjects.remove(restoredID)) != nil{for asset in restoredAssets{try? MediaPipeline.discardUncommittedImport(asset)}}
            try? FileManager.default.removeItem(at:fixture)
            if let archive=test.backupReceipt{try? FileManager.default.removeItem(at:archive.deletingLastPathComponent())}
        }
        try DebugRenderSmoke.fixture(to:fixture)
        await test.importFiles([fixture])
        assets=test.project.assets
        guard assets.count==1,let original=assets.first else{throw DeskError.empty}
        let source=try MediaPipeline.mediaURL(for:original),bytes=try Data(contentsOf:source)
        await test.createSequence(title:"Second sequence")
        guard let second=test.activeSequenceID,second != first else{throw DeskError.selectionChanged}
        await test.addExistingAsset(original.id,epoch:test.workspaceEpoch)
        await test.setCanvas(width:640,height:360)
        await test.selectSequence(first)
        guard let before=test.sequenceDocument,before.sequences.count==2 else{throw DeskError.selectionChanged}
        test.closeProject()
        guard let draft=test.drafts.first(where:{$0.id==id}) else{throw DeskError.empty}
        await test.requestBackupCheck(draft)
        guard let request=test.backupCheck else{throw DeskError.staleBackupCheck}
        let report=try await BackupPreflight.inspect(document:request.document,title:request.title)
        guard report.fitsFormat,report.payloadBytes==UInt64(bytes.count),report.items.first?.clipCount==2,
              test.backupReceipt==nil else{throw DeskError.staleBackupCheck}

        // A non-active sequence changes, with the same project ID, title
        // and original byte sizes. The old approval must still be rejected.
        var altered=before
        try altered.select(second)
        var edit=altered.activeProject;edit.canvasWidth=800
        try altered.commitActive(edit,expectedSequenceID:second)
        try altered.select(first)
        try WorkspaceProjects.saveEditingDocument(altered,id:id,expected:before)
        test.backupCheck=nil;await test.createBackup(request,report:report)
        guard test.backupReceipt==nil else{throw DeskError.staleBackupCheck}
        test.refreshDrafts()
        guard let updated=test.drafts.first(where:{$0.id==id}) else{throw DeskError.empty}
        await test.requestBackupCheck(updated)
        guard let beforeRename=test.backupCheck else{throw DeskError.staleBackupCheck}
        let beforeRenameReport=try await BackupPreflight.inspect(document:beforeRename.document,title:beforeRename.title)
        try WorkspaceProjects.rename(id,title:"Synthetic changed title")
        test.backupCheck=nil;await test.createBackup(beforeRename,report:beforeRenameReport)
        guard test.backupReceipt==nil else{throw DeskError.staleBackupCheck}
        test.refreshDrafts()
        guard let changed=test.drafts.first(where:{$0.id==id}) else{throw DeskError.empty}
        await test.requestBackupCheck(changed)
        guard let fresh=test.backupCheck else{throw DeskError.staleBackupCheck}
        let freshReport=try await BackupPreflight.inspect(document:fresh.document,title:fresh.title)
        test.backupCheck=nil
        guard freshReport.fitsFormat,fresh.title=="Synthetic changed title",fresh.document==altered else{throw DeskError.staleBackupCheck}
        await test.createBackup(fresh,report:freshReport)
        guard let archive=test.backupReceipt,let size=try archive.resourceValues(forKeys:[.fileSizeKey]).fileSize,
              UInt64(size)==freshReport.archiveBytes,try WorkspaceProjects.backupSnapshot(id).document==altered else{throw DeskError.staleBackupCheck}
        let restored=try await PortableDraftArchive.restore(archive)
        restoredID=restored
        let reopened=try WorkspaceProjects.readDocument(restored)
        restoredAssets=reopened.assets
        guard reopened.sequences.count==2,reopened.assets.count==1,
              reopened.assets.first?.id != original.id,
              try reopened.project(sequenceID:first).clips.count==1,
              try reopened.project(sequenceID:second).clips.count==1,
              try reopened.project(sequenceID:second).canvasWidth==800,
              let copy=restoredAssets.first,
              try Data(contentsOf:MediaPipeline.mediaURL(for:copy))==bytes,
              try Data(contentsOf:source)==bytes else{throw DeskError.staleBackupCheck}
        return "BACKUP_PREFLIGHT_HOST_V1: actual original counted once across two sequences, stale inactive sequence and rename refused, exact measured v2 archive length, both sequences independently restored, original unchanged."
    }

    /// Separate synthetic-only document. Exercise the real read-only lane
    /// and approved commit without touching the displayed demo or its files.
    func debugBackgroundCrop() async throws -> String {
        let test = CutDesk(recordsLastProject: false)
        test.closeProject()
        await test.newProject(persistEmpty: false)
        guard test.isProjectOpen, test.projectID != WorkspaceProjects.legacyID else { throw DeskError.empty }
        let id = test.projectID
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("angel-crop-" + UUID().uuidString + ".png")
        defer {
            let assets = test.project.assets
            test.closeProject()
            // The UUID sources belong only to this synthetic document. If
            // deletion fails, retain them rather than leaving a broken draft.
            do {
                try WorkspaceProjects.remove(id)
                for asset in assets { try? MediaPipeline.discardUncommittedImport(asset) }
            } catch { /* retain sources if the synthetic document remains */ }
            try? FileManager.default.removeItem(at: fixture)
        }
        try DebugRenderSmoke.fixture(to: fixture)
        await test.importFiles([fixture, fixture])
        guard test.project.clips.count == 2, test.project.assets.count == 2 else { throw DeskError.empty }
        let before = test.project
        let a = before.clips[0], b = before.clips[1]
        guard let source = test.asset(a) else { throw DeskError.invalidFraming }
        let url = try MediaPipeline.mediaURL(for: source)
        let bytes = try Data(contentsOf: url)
        test.choose(a)
        guard let captured = test.captureScanSource(forCrop: true) else { throw DeskError.invalidFraming }
        var interleaved = false
        test.debugScanSnapshot = { clip, medium in
            await Task.yield()
            interleaved = test.busy == nil && test.scanStatus != nil &&
                test.selectedID == a.id && clip == a && medium == source
            if interleaved { test.choose(b) }
        }
        await test.scanSmartCrop(source: captured)
        test.debugScanSnapshot = nil
        guard interleaved, test.selectedID == b.id, test.project == before,
              test.scanStatus == nil, let review = test.takeCropReview(),
              review.source.clip == a, review.source.asset == source else {
            throw NSError(domain: "Angel.BackgroundCropSmoke", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Read-only crop did not preserve the unrelated clip/selection."])
        }
        let crop = review.layout.primary
        guard abs(crop.x - 0.025) <= 0.005, abs(crop.y - 8.0/180) <= 0.006,
              abs(crop.width - 0.95) <= 0.005, abs(crop.height - 164.0/180) <= 0.006 else {
            throw DeskError.invalidFraming
        }
        await test.applyReviewedCrop(review, layout: review.layout)
        guard test.project.clips.first(where: { $0.id == a.id })?.visualLayout == review.layout,
              test.project.clips.contains(b), test.selectedID == a.id,
              test.canUndo, try Data(contentsOf: url) == bytes else {
            throw DeskError.selectionChanged
        }
        await test.undo(false)
        guard test.project == before else { throw DeskError.selectionChanged }
        // Reusing a prior review after the canvas changes is rejected even
        // when the original clip/file is still otherwise identical.
        await test.setCanvas(width: 720, height: 1280)
        let staleBaseline = test.project
        await test.applyReviewedCrop(review, layout: review.layout)
        guard test.project == staleBaseline, test.project.clips.contains(a),
              try Data(contentsOf: url) == bytes else { throw DeskError.selectionChanged }
        test.choose(a)
        test.note=nil
        await test.applyFraming(captured,layout:review.layout)
        guard test.project==staleBaseline,test.note==DeskError.selectionChanged.localizedDescription,
              let direct=test.captureScanSource(forCrop:true) else {throw DeskError.selectionChanged}
        test.choose(b)
        test.note=nil
        await test.applyFraming(direct,layout:review.layout)
        guard test.project==staleBaseline,test.note==DeskError.selectionChanged.localizedDescription
        else {throw DeskError.selectionChanged}
        test.choose(a)
        await test.applyFraming(direct,layout:review.layout)
        guard test.selection?.visualLayout==review.layout else {throw DeskError.invalidFraming}
        await test.undo(false)
        guard test.project==staleBaseline,let priorSession=test.captureScanSource(forCrop:true),
              priorSession.clip==a
        else {throw DeskError.selectionChanged}
        test.closeProject()
        await test.openProject(id)
        test.choose(a)
        guard test.project==staleBaseline,test.selection==a,test.workspaceEpoch != priorSession.epoch
        else {throw DeskError.selectionChanged}
        test.note=nil
        await test.applyFraming(priorSession,layout:review.layout)
        guard test.project==staleBaseline,test.note==DeskError.selectionChanged.localizedDescription,
              try Data(contentsOf:url)==bytes else {throw DeskError.selectionChanged}
        // A first stack on either clip must preserve the already chosen
        // portrait canvas, and undo only that layout on the active sequence.
        guard let stack = ClipVisualLayout(primary: review.layout.primary, webcam: .full),
              let firstStack = test.captureScanSource(forCrop: true) else { throw DeskError.invalidFraming }
        await test.applyFraming(firstStack, layout: stack)
        guard test.project.canvasWidth == 720, test.project.canvasHeight == 1280,
              test.selection?.visualLayout == stack else { throw DeskError.invalidFraming }
        let oneStack = test.project
        test.choose(b)
        guard let secondStack = test.captureScanSource(forCrop: true) else { throw DeskError.invalidFraming }
        await test.applyFraming(secondStack, layout: stack)
        guard test.project.canvasWidth == 720, test.project.canvasHeight == 1280,
              test.selection?.visualLayout == stack else { throw DeskError.invalidFraming }
        await test.undo(false)
        guard test.project == oneStack else { throw DeskError.selectionChanged }
        await test.undo(false)
        guard test.project == staleBaseline, try Data(contentsOf: url) == bytes else { throw DeskError.selectionChanged }
        test.choose(a)
        await test.applyMotion(a,preset:.pushIn)
        guard let moving=test.selection,moving.motion != nil,
              let sourceWithMotion=test.captureScanSource(forCrop:true) else {throw DeskError.invalidFraming}
        await test.scanSmartCrop(source:sourceWithMotion)
        guard let motionReview=test.takeCropReview(),
              let blockedLayout=ClipVisualLayout(primary:motionReview.layout.primary,webcam:.full) else {throw DeskError.invalidFraming}
        let motionBaseline=test.project
        await test.applyReviewedCrop(motionReview,layout:blockedLayout)
        guard test.project==motionBaseline,test.note==DeskError.motionConflictsWithMultiView.localizedDescription
        else {throw DeskError.invalidFraming}
        await test.applyReviewedCrop(motionReview,layout:motionReview.layout)
        guard test.selection?.visualLayout==motionReview.layout,test.selection?.motion != nil else {throw DeskError.invalidFraming}
        await test.undo(false)
        guard test.project==motionBaseline,try Data(contentsOf:url)==bytes else {throw DeskError.selectionChanged}
        return "SMART_CROP_BACKGROUND_V1: actual local 320×180 photo, source A decoded while B selected; pending crop kept project unchanged until explicit Apply to A, original bytes and B unchanged, Undo exact; stale canvas rejected. | FRAMING_ADMISSION_V1: actual reviewed photo with motion refused MultiView without false success or canvas mutation; single crop applied and Undo exact. FRAMING_SNAPSHOT_V1: actual direct framing refuses stale canvas, changed selection and reopened workspace; fresh request applies once, Undo restores exact project and original bytes. FRAMING_CANVAS_PRESERVATION_V1: actual two consecutive stacked edits retain 720×1280 and independent one-step Undos, original bytes unchanged."
    }

    func debugBackgroundMovieExport() async throws -> String {
        let test=CutDesk(recordsLastProject:false)
        await test.newProject(persistEmpty:false)
        guard test.isProjectOpen else { throw DeskError.empty }
        let id=test.projectID
        let fixture=FileManager.default.temporaryDirectory.appendingPathComponent("angel-background-movie-"+UUID().uuidString+".png")
        let queue=BackgroundMovieQueue()
        defer {
            queue.cancel()
            let assets=test.project.assets
            test.closeProject()
            do {
                try WorkspaceProjects.remove(id)
                for asset in assets { try? MediaPipeline.discardUncommittedImport(asset) }
            } catch {}
            try? FileManager.default.removeItem(at:fixture)
            for receipt in queue.receipts { try? FileManager.default.removeItem(at:receipt.url.deletingLastPathComponent()) }
        }
        try DebugRenderSmoke.fixture(to:fixture)
        await test.importFiles([fixture])
        await test.setCanvas(width:320,height:180)
        guard let source=test.project.assets.first else { throw DeskError.empty }
        let url=try MediaPipeline.mediaURL(for:source),bytes=try Data(contentsOf:url)
        let expectedProject = test.project
        var admitted: BackgroundExportSnapshot?
        let crops = FastCropController()
        var releaseRepair: CheckedContinuation<Void, Never>?
        defer {
            releaseRepair?.resume()
            test.debugCompatibilityBarrier = nil
        }
        // Model a native renderer that must finish draining after cancellation.
        // Keep the actual authored item and notification/recovery path.
        func holdRepair() async throws -> AVPlayerItem {
            test.cancelCompatiblePreview()
            await test.compatibilityTask?.value
            guard let graph = test.prepared, MediaPipeline.canRenderCompatiblePreview(graph)
            else { throw DeskError.selectionChanged }
            test.debugCompatibilityBarrier = {
                await withCheckedContinuation { releaseRepair = $0 }
            }
            let item = graph.makePlayerItem()
            test.installPreviewItem(item)
            test.previewPlaybackFailed(item)
            for _ in 0..<100 where releaseRepair == nil {
                try await Task.sleep(nanoseconds:50_000_000)
            }
            guard releaseRepair != nil, test.recoveringPreview, test.busy == nil
            else { throw DeskError.selectionChanged }
            return item
        }
        var preparations = 0
        var edited=false
        queue.debugSnapshot = { snapshot in
            preparations += 1
            guard queue.running,test.busy==nil,snapshot==admitted else { return }
            await test.setCanvas(width:360,height:200)
            edited=test.busy==nil && test.project.canvasWidth==360 && !test.matchesBackgroundMovie(snapshot)
        }
        let failedStart = try await holdRepair()
        guard try test.startBackgroundMovie(queue,crops:crops,style:nil),
              test.backgroundRenderActive,queue.running,queue.phase == .preparing,
              let captured = queue.active, captured.project == expectedProject,
              test.compatibilityTask?.isCancelled == true else { throw DeskError.selectionChanged }
        admitted = captured
        // Give the worker a scheduling turn. Without the drain dependency it
        // enters the actual pre-preparation hook while the old repair is held.
        try await Task.sleep(nanoseconds:150_000_000)
        guard preparations == 0,queue.running,test.busy == nil,
              test.player.currentItem === failedStart, test.recoveringPreview,
              test.project == captured.project else { throw DeskError.selectionChanged }
        releaseRepair?.resume(); releaseRepair = nil
        await queue.waitForCurrent()
        test.debugCompatibilityBarrier = nil
        guard preparations == 1,edited,!test.backgroundRenderActive,queue.issue==nil,
              queue.receipts.count==1,let receipt=queue.receipts.first,
              receipt.snapshot==captured,test.project.canvasWidth==360,
              !test.matchesBackgroundMovie(receipt.snapshot),
              try Data(contentsOf:url)==bytes else {
            throw NSError(domain:"Angel.BackgroundMovieSmoke",code:1,userInfo:[NSLocalizedDescriptionKey:queue.issue ?? "Background movie snapshot/edit verification failed."])
        }
        let video=AVURLAsset(url:receipt.url)
        let tracks=try await video.loadTracks(withMediaType:.video)
        guard let track=tracks.first,let duration=try? await video.load(.duration),duration.seconds>0 else { throw DeskError.empty }
        let size=try await track.load(.naturalSize)
        guard abs(size.width)==320,abs(size.height)==180 else { throw DeskError.selectionChanged }
        // Exercise the same explicit resume host offered in the shipping
        // queue. The earlier capture belongs to the old canvas.
        let variant = try ExportPreset(name:"Small variant",width:320,height:320)
        guard queue.enqueue(captured,presets:[variant]), !queue.running,
              queue.jobs.filter({ $0.status.queued }).count == 1 else { throw DeskError.selectionChanged }
        let staged = queue.jobs
        queue.debugSnapshot = { _ in preparations += 1 }
        let failedResume = try await holdRepair()
        guard !test.resumeStagedMovies(queue,crops:crops,foreground:false), queue.jobs == staged,
              test.resumeStagedMovies(queue,crops:crops,foreground:true), test.backgroundRenderActive,
              test.compatibilityTask?.isCancelled == true,
              !test.resumeStagedMovies(queue,crops:crops,foreground:true)
        else { throw DeskError.selectionChanged }
        try await Task.sleep(nanoseconds:150_000_000)
        guard preparations == 1,queue.running,queue.phase == .preparing,test.busy == nil,
              test.player.currentItem === failedResume, test.recoveringPreview
        else { throw DeskError.selectionChanged }
        releaseRepair?.resume(); releaseRepair = nil
        await queue.waitForCurrent()
        test.debugCompatibilityBarrier = nil
        queue.debugSnapshot=nil
        guard preparations == 2,!queue.running,!test.backgroundRenderActive,queue.issue == nil,
              !test.recoveringPreview,test.player.currentItem === failedResume,
              queue.receipts.count == 2,queue.receipts.allSatisfy({ $0.snapshot == captured }),
              test.project.canvasWidth == 360,try Data(contentsOf:url) == bytes
        else { throw NSError(domain:"Angel.BackgroundMovieSmoke",code:2,userInfo:[NSLocalizedDescriptionKey:queue.issue ?? "Staged export host failed."]) }
        // Restore a usable preview through the ordinary retry path before
        // exercising the independent foreground-export playhead contract.
        await test.retryPreview()
        // A foreground export temporarily releases the decoder. Confirm a
        // real restored seek ends on the paused playhead without editing.
        let savedProject=test.project
        let tick:Int64=720
        test.seek(to:tick)
        for _ in 0..<150 where test.seekPending || test.playheadTick() != tick {
            try await Task.sleep(for:.milliseconds(40))
        }
        guard !test.seekPending,test.playheadTick()==tick else {throw DeskError.seekInProgress}
        await test.exportMovie()
        defer {for movie in test.movieExports { try? FileManager.default.removeItem(at:movie.url.deletingLastPathComponent()) }}
        for _ in 0..<150 where test.seekPending || test.playheadTick() != tick {
            try await Task.sleep(for:.milliseconds(40))
        }
        guard !test.seekPending,test.playheadTick()==tick,test.project==savedProject,
              test.movieExports.count==1,try Data(contentsOf:url)==bytes else {throw DeskError.seekInProgress}
        return "BACKGROUND_EXPORT_PREVIEW_DRAIN_V1: actual new and staged queue jobs wait for cancelled item-scoped recovery to exit before media preparation; editor remains accessible, duplicate resume rejected, two verified outputs, no stale preview. | FOREGROUND_EXPORT_PLAYHEAD_V1: actual small foreground movie restores paused tick 720 and keeps the project/source unchanged. | EXPORT_RESUME_HOST_V1: explicit staged job starts once with old sequence snapshot; unavailable foreground rejects without mutation; render lease released. | BACKGROUND_MOVIE_SNAPSHOT_V1: actual independent 320×180 MP4 rendered while a real editor canvas edit to 360×200 succeeded, earlier snapshot receipt classified correctly, source bytes unchanged. No preview item replaced by export."
    }

    func debugBackgroundImport() async throws -> String {
        let test = CutDesk(recordsLastProject: false)
        test.closeProject()
        await test.newProject(persistEmpty: false)
        guard test.isProjectOpen, test.projectID != WorkspaceProjects.legacyID else { throw DeskError.empty }
        let id = test.projectID
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("angel-import-" + UUID().uuidString + ".png")
        var owned: [MediaAsset] = []
        defer {
            test.closeProject()
            do {
                try WorkspaceProjects.remove(id)
                for asset in owned { try? MediaPipeline.discardUncommittedImport(asset) }
            } catch { /* retain if the test project remains saved */ }
            try? FileManager.default.removeItem(at: fixture)
        }
        try DebugRenderSmoke.fixture(to: fixture)
        let bytes = try Data(contentsOf: fixture)
        await test.importFiles([fixture])
        guard let original = test.project.assets.first, let selected = test.selection else { throw DeskError.empty }
        owned.append(original)
        var interleaved = false
        await test.prepareImport([fixture, fixture], title: "Preparing fixture media") { source in
            let asset = try await MediaPipeline.importFile(source)
            owned.append(asset)
            if owned.count == 2 {
                interleaved = test.busy == nil && test.scanStatus?.completed == 0 &&
                    test.project.assets == [original]
                await test.setCanvas(width: 720, height: 1280)
                guard test.project.canvasWidth == 720 else { throw DeskError.selectionChanged }
            }
            return asset
        }
        guard interleaved, let prepared = test.pendingImport, prepared.assets.count == 2,
              test.project.assets == [original], test.project.canvasWidth == 720,
              test.scanStatus == nil, test.selectedID == selected.id else {
            throw NSError(domain: "Angel.BackgroundImportSmoke", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Preparing files blocked the unrelated edit or changed its project."])
        }
        let before = test.project
        await test.applyPreparedImport()
        guard test.pendingImport == nil, test.project.assets == [original] + prepared.assets,
              test.project.clips.first == selected, test.project.canvasWidth == 720,
              test.selectedID == selected.id, test.canUndo,
              test.project.clips.map(\.timelineStartTicks) == [0, 1800, 3600] else {
            throw DeskError.selectionChanged
        }
        for asset in owned {
            guard try Data(contentsOf: MediaPipeline.mediaURL(for: asset)) == bytes else {
                throw DeskError.selectionChanged
            }
        }
        await test.undo(false)
        guard test.project == before else { throw DeskError.selectionChanged }
        await test.prepareFiles([fixture])
        guard let discard = test.pendingImport?.assets.first else { throw DeskError.empty }
        let discardURL = try MediaPipeline.mediaURL(for: discard)
        test.discardPreparedImport()
        guard test.pendingImport == nil, !FileManager.default.fileExists(atPath: discardURL.path),
              test.project == before else { throw DeskError.selectionChanged }
        var canceledURL: URL?
        await test.prepareImport([fixture], title: "Cancel fixture import") { source in
            let asset = try await MediaPipeline.importFile(source)
            canceledURL = try MediaPipeline.mediaURL(for: asset)
            test.cancelScan()
            return asset
        }
        guard let canceledURL, !FileManager.default.fileExists(atPath: canceledURL.path),
              test.pendingImport == nil, test.project == before else { throw DeskError.selectionChanged }
        // A provider can finish after cancellation, while the user has
        // opened another project. Preserve the global draining indicator;
        // never admit the old bytes to the new workspace or unlock early.
        let draining=CutDesk(recordsLastProject:false)
        await draining.newProject(persistEmpty:false)
        var release:CheckedContinuation<Void,Never>?
        var stagedURL:URL?
        let oldOperation=Task { @MainActor in
            await draining.prepareImport([fixture],title:"Held provider fixture") { source in
                let asset=try await MediaPipeline.importFile(source)
                do {
                    try Task.checkCancellation()
                    stagedURL=try MediaPipeline.mediaURL(for:asset)
                    await withCheckedContinuation { release=$0 }
                    return asset
                } catch {
                    try? MediaPipeline.discardUncommittedImport(asset)
                    throw error
                }
            }
        }
        for _ in 0..<150 where release == nil {try await Task.sleep(for:.milliseconds(20))}
        guard let continuation=release,let oldURL=stagedURL else {
            oldOperation.cancel();release?.resume();await oldOperation.value
            throw DeskError.selectionChanged
        }
        draining.closeProject()
        await draining.newProject(persistEmpty:false)
        let freshEpoch=draining.workspaceEpoch
        let visibleDrain=draining.isProjectOpen && !draining.canPrepareImport &&
            draining.scanStatus?.title == "Finishing cancellation of the previous media task"
        continuation.resume();release=nil
        await oldOperation.value
        guard visibleDrain,draining.canPrepareImport,draining.scanStatus==nil,
              draining.workspaceEpoch==freshEpoch,draining.project.clips.isEmpty,
              draining.pendingImport==nil,!FileManager.default.fileExists(atPath:oldURL.path) else {
            throw DeskError.selectionChanged
        }
        draining.closeProject()
        let first = try await debugFirstVideoImport()
        return "IMPORT_DRAIN_UI_STATE_V1: held provider remains visible and blocks a second import until old work drains; stale source removed and new workspace unchanged. | BACKGROUND_IMPORT_V1: actual local media staged while unrelated canvas edit succeeded; current lane ends used, existing clip and original bytes unchanged, one Undo, discard and canceled staging removed only uncommitted copies. | " + first
    }


    /// Real generated video, same preparation and commit that Home uses.
    /// No public media or provider data in this fixture.
    private func debugFirstVideoImport() async throws -> String {
        let first = CutDesk(recordsLastProject: false)
        first.closeProject()
        await first.newProject(persistEmpty: false)
        guard let intent = first.firstImportIntent(), first.projectID != WorkspaceProjects.legacyID else {
            throw DeskError.empty
        }
        let id = first.projectID
        let drafted = try WorkspaceProjects.url(for: id)
        let movie = try await DemoFixture.make()
        let bytes = try Data(contentsOf: movie)
        var owned: [MediaAsset] = []
        defer {
            first.closeProject()
            do {
                try WorkspaceProjects.remove(id)
                for asset in owned { try? MediaPipeline.discardUncommittedImport(asset) }
            } catch {}
            try? FileManager.default.removeItem(at: movie)
        }
        guard !FileManager.default.fileExists(atPath: drafted.path) else { throw DeskError.selectionChanged }
        await first.prepareFiles([movie], firstImport: intent)
        owned += first.project.assets
        guard first.pendingImport == nil, first.project.assets.count == 1, first.project.clips.count == 1,
              let asset = first.project.assets.first, asset.kind == .video,
              first.selection == first.project.clips.first, first.player.currentItem != nil, first.canUndo,
              FileManager.default.fileExists(atPath: drafted.path),
              try Data(contentsOf: MediaPipeline.mediaURL(for: asset)) == bytes,
              try Data(contentsOf: movie) == bytes else {
            throw DeskError.selectionChanged
        }
        // Native item/seek admission: simulate replacement after a user Play
        // using the real local fixture. No synthetic clock or second Play tap.
        // The separate Release upgrade exercises an actual composition failure.
        let previewProject = first.project
        let previewDraft = try Data(contentsOf: drafted)
        first.installPreviewItem(AVPlayerItem(url:movie))
        first.seek(to:0)
        for _ in 0..<100 where first.seekPending {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard !first.seekPending else { throw DeskError.seekInProgress }
        first.playPreview()
        guard let playIntent=first.previewPlayIntent else {throw DeskError.selectionChanged}
        first.player.pause() // internal decoder pause, not an explicit user Pause
        first.installPreviewItem(AVPlayerItem(url:movie),preservingPlaybackIntent:true)
        first.seek(to:600,resuming:playIntent)
        for _ in 0..<100 {
            if !first.seekPending, let tick=first.playheadTick(), tick>690 {break}
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard !first.seekPending, let advanced=first.playheadTick(), advanced>690 else {throw DeskError.selectionChanged}
        first.player.pause()
        first.installPreviewItem(AVPlayerItem(url:movie),preservingPlaybackIntent:true)
        first.seek(to:600,resuming:playIntent)
        first.pausePreview() // explicit Pause must win over the queued callback
        for _ in 0..<100 where first.seekPending {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        try await Task.sleep(nanoseconds:300_000_000)
        guard !first.seekPending, first.previewPlayIntent==nil, first.player.rate==0,
              let heldTick=first.playheadTick(), abs(heldTick-600)<=1,
              first.project==previewProject, first.canUndo,
              try Data(contentsOf:drafted)==previewDraft else {throw DeskError.selectionChanged}
        // Force delivery on a real authored AVPlayerItem, then suspend
        // before any private rendering. The historical global operation
        // would set busy while passive preroll recovery was outstanding.
        await first.setCanvas(width:320,height:180)
        let smallProject = first.project
        let smallDraft = try Data(contentsOf: drafted)
        guard smallProject.canvasWidth == 320, smallProject.canvasHeight == 180,
              let graph = first.prepared, MediaPipeline.canRenderCompatiblePreview(graph) else {
            throw DeskError.selectionChanged
        }
        first.cancelCompatiblePreview()
        await first.compatibilityTask?.value
        var releaseRecovery: CheckedContinuation<Void, Never>?
        defer {
            releaseRecovery?.resume()
            first.debugCompatibilityBarrier = nil
        }
        first.debugCompatibilityBarrier = {
            await withCheckedContinuation { releaseRecovery = $0 }
        }
        let failed = graph.makePlayerItem()
        first.installPreviewItem(failed)
        first.previewPlaybackFailed(failed)
        for _ in 0..<100 where releaseRecovery == nil {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard releaseRecovery != nil, first.recoveringPreview, first.busy == nil,
              first.operation == nil, first.player.currentItem === failed,
              first.project == smallProject, first.canUndo,
              try Data(contentsOf:drafted) == smallDraft else { throw DeskError.selectionChanged }
        first.seek(to:600)
        guard !first.seekPending, first.previewFailurePosition == 600 else { throw DeskError.seekInProgress }
        first.cancelCompatiblePreview()
        let cancelled = first.compatibilityTask
        guard cancelled?.isCancelled == true else { throw DeskError.selectionChanged }
        releaseRecovery?.resume(); releaseRecovery = nil
        await cancelled?.value
        guard !first.recoveringPreview, first.busy == nil, first.player.currentItem === failed,
              first.previewFailed, first.project == smallProject else { throw DeskError.selectionChanged }

        // A foreground edit claims the project, interrupts the new private
        // render and waits for its real cancellation before committing.
        let secondFailure = graph.makePlayerItem()
        first.installPreviewItem(secondFailure)
        first.previewPlaybackFailed(secondFailure)
        for _ in 0..<100 where releaseRecovery == nil {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard releaseRecovery != nil, first.recoveringPreview, first.busy == nil else {
            throw DeskError.selectionChanged
        }
        let edit = Task { @MainActor in await first.undo(false) }
        for _ in 0..<100 where first.busy == nil {
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard first.busy != nil, first.compatibilityTask?.isCancelled == true,
              first.project == smallProject else { throw DeskError.selectionChanged }
        releaseRecovery?.resume(); releaseRecovery = nil
        await edit.value
        first.debugCompatibilityBarrier = nil
        guard first.project == previewProject, first.canUndo, first.canRedo, !first.recoveringPreview,
              first.compatibilityTask == nil, first.player.currentItem !== secondFailure else {
            throw DeskError.selectionChanged
        }

        await first.undo(false)
        guard first.project == intent.pristine, first.canRedo else { throw DeskError.selectionChanged }

        // Separate fresh workspace; if an unrelated edit changes the
        // destination during staging, never silently consume the batch.
        let stale = CutDesk(recordsLastProject: false)
        stale.closeProject()
        await stale.newProject(persistEmpty: false)
        guard let staleIntent = stale.firstImportIntent() else { throw DeskError.empty }
        let staleID = stale.projectID
        var staleOwned: [MediaAsset] = []
        defer {
            stale.closeProject()
            do {
                try WorkspaceProjects.remove(staleID)
                for asset in staleOwned { try? MediaPipeline.discardUncommittedImport(asset) }
            } catch {}
        }
        await stale.prepareImport([movie], title: "Preparing first video", firstImport: staleIntent) { source in
            let asset = try await MediaPipeline.importFile(source)
            staleOwned.append(asset)
            await stale.setCanvas(width: 720, height: 1280)
            return asset
        }
        guard let pending = stale.pendingImport, pending.assets == staleOwned,
              stale.project.clips.isEmpty, stale.project.canvasWidth == 720 else { throw DeskError.selectionChanged }
        await stale.applyPreparedImport(expectedID: pending.id)
        guard stale.pendingImport == nil, stale.project.clips.count == 1,
              stale.project.canvasWidth == 720, stale.player.currentItem != nil else { throw DeskError.selectionChanged }
        // A real preview is prepared while the initial admission is valid.
        // Force the foreground transition at its last synchronous boundary:
        // before the fix this would incorrectly publish the draft and consume
        // the staged media. The only simulated input is the foreground gate.
        let suspended = CutDesk(recordsLastProject:false)
        await suspended.newProject(persistEmpty:false)
        guard let suspendedIntent = suspended.firstImportIntent() else {throw DeskError.empty}
        let suspendedID = suspended.projectID
        let suspendedDraft = try WorkspaceProjects.url(for:suspendedID)
        var suspendedOwned: [MediaAsset] = []
        defer {
            suspended.closeProject()
            do {
                try WorkspaceProjects.remove(suspendedID)
                for asset in suspendedOwned {try? MediaPipeline.discardUncommittedImport(asset)}
            } catch {}
        }
        suspended.debugFirstImportForeground = true
        var reachedBoundary = false
        suspended.debugAfterPreviewBeforePersist = { [weak suspended] in
            reachedBoundary = true
            suspended?.debugFirstImportForeground = false
        }
        await suspended.prepareFiles([movie],firstImport:suspendedIntent)
        suspendedOwned += suspended.pendingImport?.assets ?? suspended.project.assets
        guard reachedBoundary, let held = suspended.pendingImport, held.assets == suspendedOwned,
              suspended.project == suspendedIntent.pristine, !suspended.canUndo, !suspended.canRedo,
              suspended.player.currentItem == nil, suspended.busy == nil,
              !FileManager.default.fileExists(atPath:suspendedDraft.path),
              let staged = suspendedOwned.first, try Data(contentsOf:MediaPipeline.mediaURL(for:staged)) == bytes else {
            throw DeskError.selectionChanged
        }
        // Explicit approval still commits exactly once; automatic foreground
        // admission is intentionally not required for this user-driven path.
        suspended.debugFirstImportForeground = nil
        await suspended.applyPreparedImport(expectedID:held.id)
        guard suspended.pendingImport == nil, suspended.project.assets == suspendedOwned,
              suspended.project.clips.count == 1, suspended.canUndo,
              FileManager.default.fileExists(atPath:suspendedDraft.path),
              try Data(contentsOf:MediaPipeline.mediaURL(for:staged)) == bytes else {throw DeskError.selectionChanged}
        return "PREVIEW_NONBLOCKING_RECOVERY_V1: actual failed-item recovery held without workspace lock, seek intent retained, explicit cancel preserves draft, foreground Undo cancels and drains private work. | PREVIEW_PLAY_INTENT_V1: actual replacement AVPlayerItem seeks, one explicit Play resumes clock, explicit Pause cancels queued resume, project and saved bytes unchanged. | FIRST_IMPORT_FINAL_ADMISSION_V1: real prepared video deferred before draft write on lost foreground, staged bytes unchanged and explicit retry committed once. | FIRST_VIDEO_IMPORT_V1: generated video opens automatically in pristine Home workspace, exact source and one Undo; changed canvas retains review and explicit add."
    }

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
        await run("Preparing demo media") { [self] in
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
            let audioURL = try DemoFixture.makeAudio()
            defer { DemoFixture.discardAudio(at: audioURL) }
            try await append([audioURL])
            // The disposable demo has a real video and audio track. Split the
            // actual video halfway to demonstrate proportional clip geometry.
            guard let video = project.clips.first(where: { $0.id == clip.id }) else { throw DeskError.empty }
            let halfway = Int64(Project.timescale) * 3
            if video.sourceDurationTicks > halfway {
                var demo = project
                _ = try demo.split(clipID: video.id, atTimelineTick: video.timelineStartTicks + halfway)
                try await commit(demo, selecting: video.id)
            } else {
                selectedID = video.id
                seek(to: video.timelineStartTicks)
            }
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
    func refreshMovieReceipts() {
        movieExports.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
        quickExports.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
    }
    func exportQuick(_ kind: QuickOutputKind) async {
        guard !backgroundRenderActive else { note="Finish or cancel the background export first.";return }
        await run(kind == .audio ? "Extracting timeline audio" : "Saving clean frame") { [self] in
            guard let prepared, length > 0 else { throw DeskError.empty }
            let at = playheadTick()
            if kind == .frame, seekPending || at == nil { throw QuickOutputIssue.invalidTime }
            let fm = FileManager.default
            let folder = fm.temporaryDirectory.appendingPathComponent("Angel-Quick-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let destination = folder.appendingPathComponent(kind.filename)
            do {
                let receipt: QuickOutputReceipt
                switch kind {
                case .audio:
                    receipt = try await QuickOutput.audio(prepared, durationTicks: length, to: destination)
                case .frame:
                    guard let at else { throw QuickOutputIssue.invalidTime }
                    receipt = try await QuickOutput.frame(prepared, requestedTick: at, durationTicks: length, to: destination)
                }
                try Task.checkCancellation()
                quickExports.removeAll { $0.kind == kind }
                quickExports.append(receipt)
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
    }

    func exportMovie(captionStyle: CaptionBurnStyle? = nil) async {
        guard !backgroundRenderActive else { note="Finish or cancel the background export first.";return }
        guard scanOperation == nil else {
            scanNotice = "Finish or cancel the source scan before rendering a full movie."
            return
        }
        guard !seekPending else {note=DeskError.seekInProgress.localizedDescription;return}
        await run(captionStyle == nil ? "Rendering clean MP4" : "Rendering MP4 with captions") { [self] in
            guard let preview = prepared else { throw DeskError.empty }
            let plan: CaptionBurnPlan?
            if let style = captionStyle {
                guard let requested = try CaptionBurnPlan.make(project: project, style: style)
                else { throw DeskError.noBurnCaptions }
                plan = requested
            } else { plan = nil }
            let epoch = workspaceEpoch
            let at = playheadTick() ?? 0
            // Release the preview decoder before full-resolution rendering.
            let compatible = compatiblePreviewMovie
            seekToken=UUID();seekPending=false
            installPreviewItem(nil)
            defer {
                if isProjectOpen, workspaceEpoch == epoch {
                    if let compatible {
                        installPreviewItem(AVPlayerItem(url: compatible.url), compatible: compatible)
                    } else { installPreviewItem(preview.makePlayerItem()) }
                    seek(to:min(length,max(0,at)))
                }
            }
            let render = try await MediaPipeline.prepare(project, fullResolutionStills: true)
            let fm = FileManager.default
            let folder = fm.temporaryDirectory
                .appendingPathComponent("ZXC-Movie-" + UUID().uuidString, isDirectory: true)
            guard !fm.fileExists(atPath: folder.path) else { throw DeskError.movieDestinationExists }
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appendingPathComponent(captionStyle == nil ? "Angel-Clean.mp4" : "Angel-Captioned.mp4")
            do {
                try await MediaPipeline.export(render, to: url, captionPlan: plan)
                try Task.checkCancellation()
                let result = MovieExport(url: url, captionStyle: captionStyle)
                movieExports.removeAll {
                    ($0.captionStyle == nil) == (captionStyle == nil)
                }
                movieExports.append(result)
                // Successful temporary movies stay available to an outstanding
                // share provider. Stale receipts are removed immediately from
                // UI; the OS can reclaim the private temporary files later.
            } catch {
                try? fm.removeItem(at: folder)
                throw error
            }
        }
    }
}

private struct TrimPanel: View {
    let clip: Clip
    let assetDuration: Int64
    let apply: (Int64, Int64, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var left: Double
    @State private var right: Double
    @State private var ripple = true

    init(clip: Clip, assetDuration: Int64, apply: @escaping (Int64, Int64, Bool) -> Void) {
        let full = max(1, assetDuration)
        self.clip = clip
        self.assetDuration = full
        self.apply = apply
        _left = State(initialValue: Double(clip.sourceStartTicks) / Double(full))
        _right = State(initialValue: Double(clip.sourceStartTicks + clip.sourceDurationTicks) / Double(full))
    }

    private var start: Int64 { clip.sourceStartTicks }
    private var end: Int64 { start + clip.sourceDurationTicks }
    private var minFraction: Double { ripple ? 0 : Double(start) / Double(assetDuration) }
    private var maxFraction: Double { ripple ? 1 : Double(end) / Double(assetDuration) }

    private func tick(_ fraction: Double) -> Int64 {
        if fraction <= 0 { return 0 }
        if fraction >= 1 { return assetDuration }
        let value = Double(assetDuration) * fraction
        guard value < Double(Int64.max) else { return assetDuration }
        return max(0, min(assetDuration, Int64(value.rounded())))
    }
    private var leftTick: Int64 {
        max(ripple ? 0 : start, min(tick(left), (ripple ? assetDuration : end) - 1))
    }
    private var rightTick: Int64 {
        min(ripple ? assetDuration : end, max(tick(right), leftTick + 1))
    }
    private func seconds(_ t: Int64) -> String { timeLabel(Double(t) / Double(Project.timescale)) }
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Toggle("Ripple trim", isOn: $ripple)
                    .onChange(of: ripple) { _, enabled in
                        if !enabled {
                            left = max(left, minFraction)
                            right = min(right, maxFraction)
                            if left > right { left = minFraction; right = maxFraction }
                        }
                    }
                SectionLine(title: "Source in", detail: seconds(leftTick))
                Slider(value: Binding(get: { left }, set: { left = max(minFraction, min($0, right)) }), in: minFraction...maxFraction)
                    .accessibilityLabel("Trim start").accessibilityValue(seconds(leftTick))
                SectionLine(title: "Source out", detail: seconds(rightTick))
                Slider(value: Binding(get: { right }, set: { right = min(maxFraction, max($0, left)) }), in: minFraction...maxFraction)
                    .accessibilityLabel("Trim end").accessibilityValue(seconds(rightTick))
                Label("Keeps " + seconds(rightTick - leftTick) +
                      (ripple ? ". Later clips on this lane move; other lanes stay fixed." : ". Other clips stay in place."),
                      systemImage: "timeline.selection")
                    .font(.footnote).foregroundStyle(.secondary)
                if ripple {
                    Text("Drag to restore previously trimmed source material. No original media is changed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(22).navigationTitle("Trim clip").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(leftTick, rightTick, ripple); dismiss() }
                        .disabled(leftTick == start && rightTick == end)
                }
            }
        }.presentationDetents([.medium, .large])
    }
}

private struct PhotoDurationPanel: View {
    let clip: Clip
    let apply: (Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var seconds: Double
    init(clip: Clip, apply: @escaping (Int64) -> Void) {
        self.clip = clip; self.apply = apply
        _seconds = State(initialValue: min(60, max(0.25, Double(clip.sourceDurationTicks) / Double(Project.timescale))))
    }
    private var ticks: Int64 { Int64((seconds * Double(Project.timescale)).rounded()) }
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                SectionLine(title: "Duration", detail: String(format: "%.2f s", seconds))
                Slider(value: $seconds, in: 0.25...60, step: 0.25)
                    .accessibilityLabel("Photo duration")
                HStack {
                    ForEach([1, 3, 5, 10, 30], id: \.self) { value in
                        Button("\(value)s") { seconds = Double(value) }.buttonStyle(.bordered)
                    }
                }
                Text("The photo remains still for this duration. Later clips on this lane move; separate audio remains fixed.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }.padding(22)
            .navigationTitle("Photo duration").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(ticks); dismiss() }.disabled(ticks == clip.sourceDurationTicks)
                }
            }
        }.presentationDetents([.medium, .large])
    }
}
private struct FramingSheet: Identifiable {
    let source: CutDesk.ScanSource
    var cropReview: CutDesk.CropReview? = nil
    var clip: Clip { source.clip }
    var asset: MediaAsset { source.asset }
    var id: UUID { clip.id }
}

private enum ToolGroup: String, CaseIterable {
    case edit = "Edit", frame = "Frame", ai = "AI", audio = "Audio"

    var icon: String {
        switch self {
        case .edit: return "scissors"
        case .frame: return "crop"
        case .ai: return "sparkles"
        case .audio: return "waveform"
        }
    }
}

private struct CompactShelfRailKey: EnvironmentKey {
    static let defaultValue = false
}
private extension EnvironmentValues {
    var compactShelfRail: Bool {
        get { self[CompactShelfRailKey.self] }
        set { self[CompactShelfRailKey.self] = newValue }
    }
}

struct ShelfTile: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.compactShelfRail) private var compactRail
    let title: String
    let icon: String
    var accent: Color = .white
    var body: some View {
        VStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 17, weight: .medium))
                .foregroundStyle(accent)
            Text(LocalizedStringKey(title)).font(.caption.weight(.medium))
                .multilineTextAlignment(.center).foregroundStyle(.primary)
                .lineLimit(compactRail ? 2 : nil)
                .minimumScaleFactor(compactRail ? 0.8 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 4).padding(.vertical, 7)
            .frame(minWidth: compactRail ? 96 : nil, maxWidth: .infinity,
                   minHeight: compactRail ? 64 : 55, maxHeight: compactRail ? 64 : nil)
            .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
            .contentShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct EditorView: View {
    @Environment(\.editorPalette) private var palette
    @StateObject private var desk = CutDesk()
    @StateObject private var fastCrop = FastCropController()
    @StateObject private var backgroundMovie = BackgroundMovieQueue()
    @State private var showBackgroundMovies = false
    @State private var showWorkspaceTasks = false
    @AppStorage("angel.workspace.activityDock.v1") private var showActivityDock = false
    @State private var afterTaskPanel: (() -> Void)?

    @State private var showFastCrop = false
    @State private var fastCropEditSource: URL?
    @State private var studio: StudioRequest?
#if DEBUG
    @State private var debugPhotoSwitchFixture:PickerOwnedFile?
    @State private var sliderFixture: PickerOwnedFile?
#endif
    @State private var showHomeWhenClosed = true
    @State private var showSettings = false
    @State private var showFullscreenPreview = false
    @State private var previewZoom = PlayerViewportZoom()
    @State private var sequenceTitle = ""
    @State private var showProjectMedia = false
    @State private var mediaQuery = ""
    @State private var sequenceDialog: SequenceDialog?
    @State private var pendingSequenceRemoval: TimelineSequence?
    @State private var pickingFiles = false
    @State private var pickingPhotos = false
    @State private var pickerEpoch: UUID?
    @State private var firstImportIntent: CutDesk.FirstImportIntent?
    @State private var photosItems: [PhotosPickerItem] = []
    @State private var trimming: Clip?
    @State private var durationPhoto: Clip?
    @State private var inlineDurationPhoto: Clip?
    @State private var inlineAudioMix: AudioMixRequest?
    @State private var inlineVelocity: Clip?
    @State private var sheetVelocity: Clip?
    @State private var showBeatWorkshop = false
    @AppStorage("angel.workspace.quickPocket.v1") private var quickPocketStored = "__default__"
    @State private var framing: FramingSheet?
    @State private var audioMixRequest: AudioMixRequest?
    @State private var colorGradeRequest: ColorGradeRequest?
    @State private var timedEffectRequest: ColorGradeRequest?
    @State private var greenScreenRequest: GreenScreenRequest?
    @State private var privacyMaskRequest: PrivacyMaskRequest?
    @State private var subjectRequest: VideoSubjectRequest?
    @State private var cleanPlateRequest: PrivacyMaskRequest?
    @State private var highlightTask: Task<Void, Never>?
    @State private var captionTask: Task<Void, Never>?
    @State private var beatTask: Task<Void, Never>?
    @State private var cropTask: Task<Void, Never>?
    @State private var showCaptions = true
    @State private var captionStyle: CaptionBurnStyle = .classic
    @State private var toolGroup: ToolGroup = .edit
    @State private var compactToolsOpen = true
    @State private var largePortraitPreview = false
    @AppStorage("angel.workspace.landscapeSplit.v1") private var landscapeSplit = 0.45
    @AppStorage("angel.workspace.previewOnRight.v1") private var previewOnRight = false
    @AppStorage("angel.workspace.inspectorTab.v1") private var landscapeInspectorTab = "timeline"
    @State private var landscapeFocusPreview = false
    @AppStorage("angel.workspace.floatingTools.v1") private var floatingTools = false
    @AppStorage("angel.workspace.magneticDock.v1") private var magneticDock = true
    @State private var floatingWindowMode: FloatingWindowMode = .normal
    @State private var toolsDockedBesideTimeline = false
    @AppStorage("angel.workspace.floatingX.v1") private var floatingX = 0.65
    @AppStorage("angel.workspace.floatingY.v1") private var floatingY = 0.0
    @AppStorage("angel.workspace.floatingWidth.v1") private var floatingWidth = 0.46
    @AppStorage("angel.workspace.floatingHeight.v1") private var floatingHeight = 0.72
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    private var scale: Double { Double(Project.timescale) }
    private var count: Int { desk.project.clips.count }

    private var availableGroups: [ToolGroup] {
        guard let clip = desk.selection, let asset = desk.asset(clip) else { return [] }
        var groups: [ToolGroup] = [.edit]
        if asset.kind != .audio { groups.append(.frame) }
        if asset.kind == .video, !clip.reversed { groups.append(.ai) }
        if asset.kind != .image, !clip.reversed { groups.append(.audio) }
        return groups
    }

    private var shownGroup: ToolGroup {
        availableGroups.contains(toolGroup) ? toolGroup : .edit
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 700 && !typeSize.isAccessibilitySize
            let phoneLandscape = proxy.size.width >= 560 && proxy.size.width > proxy.size.height &&
                !typeSize.isAccessibilitySize
            // The contextual shelf stays within thumb reach on a regular
            // portrait phone. Allow it to flow in the scroll view in a short
            // landscape window or with large accessibility fonts.
            let pinned = !wide && proxy.size.height >= 650 &&
                !typeSize.isAccessibilitySize && desk.selection != nil
            let multiLaneCompact = pinned && Set(desk.project.clips.map(\.track)).count > 1
            let standardHeight = min(248, max(160, proxy.size.height * 0.235))
            // The real V9 Simulator capture showed the second track below
            // the pinned tools. On phones with multiple lanes prioritize the
            // editable timeline, keeping an explicit larger-preview option.
            let portraitHeight = multiLaneCompact && !largePortraitPreview
                ? min(170, max(125, proxy.size.height * 0.19)) : standardHeight
            let wideHeight = min(420, max(135, proxy.size.height - 155))
            if !desk.isProjectOpen {
                if showHomeWhenClosed {
                    startHome
                } else {
                    projectsHome
                }
            } else if count == 0 && desk.sequences.count <= 1 && !desk.canUndo && !desk.canRedo {
                // Keep the Home presentation host mounted while the system
                // picker delivers and stages the first media. Only a
                // committed clip switches this pristine workspace to editor.
                startHome
            } else {
            VStack(spacing: 0) {
                if !phoneLandscape { header }
                if !phoneLandscape { Rectangle().fill(palette.hairline).frame(height: 1) }
                if phoneLandscape {
                    AnyView(landscapeWorkspace).padding(.horizontal, 6).padding(.vertical, 4)
                } else {
                ScrollView {
                    if wide {
                        HStack(alignment: .top, spacing: 14) {
                            AnyView(previewWorkspace(height: wideHeight, compactTransport: false))
                                .frame(maxWidth: .infinity)
                            VStack(spacing: 12) {
                                AnyView(timelineCard)
                                if desk.selection != nil { AnyView(toolShelf()) }
                            }.frame(maxWidth: .infinity)
                        }
                        .frame(maxWidth: 1180)
                        .padding(.horizontal, 20).padding(.vertical, 14)
                        .frame(maxWidth: .infinity)
                    } else {
                        VStack(spacing: 12) {
                            AnyView(previewWorkspace(height: portraitHeight, compactTransport: !typeSize.isAccessibilitySize, canResizePreview: multiLaneCompact))
                            AnyView(timelineCard)
                            if !pinned, desk.selection != nil { AnyView(toolShelf()) }
                        }.frame(maxWidth: 700)
                            .padding(.horizontal, 12).padding(.vertical, 12)
                            .frame(maxWidth: .infinity)
                    }
                }
                .scrollIndicators(.hidden)
                }
                if pinned && !phoneLandscape {
                    Rectangle().fill(palette.hairline).frame(height: 1)
                    AnyView(toolShelf(collapsible: true, compactRail: true)).padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 5)
                        .background(palette.ground)
                }
            }
            .disabled(desk.busy != nil)
            }
        }
        .background(palette.ground.ignoresSafeArea())
        .activityDock(items: showActivityDock ? activityItems : [], scope: desk.workspaceEpoch,
                      blocked: desk.busy != nil || showWorkspaceTasks || showFullscreenPreview,
                      shortcut: nil)
        .overlay {
            if let busy = desk.busy, desk.isProjectOpen { busyOverlay(busy) }
        }
        .task {
#if DEBUG
            let startupTest = ProcessInfo.processInfo.arguments
#if targetEnvironment(simulator)
            if startupTest.contains("--angel-picker-seed") {
                do {
                    let root = FileManager.default.temporaryDirectory.appendingPathComponent("angel-picker-seed",isDirectory:true)
                    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
                    let photo = root.appendingPathComponent("QA-no-border.png")
                    guard let ctx=CGContext(data:nil,width:320,height:180,bitsPerComponent:8,bytesPerRow:320*4,
                              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
                    else { throw DeskError.photosUnavailable }
                    ctx.setFillColor(red:0.12,green:0.8,blue:0.15,alpha:1)
                    ctx.fill(CGRect(x:0,y:0,width:320,height:180))
                    guard let image=ctx.makeImage(),
                          let destination=CGImageDestinationCreateWithURL(photo as CFURL,UTType.png.identifier as CFString,1,nil)
                    else { throw DeskError.photosUnavailable }
                    CGImageDestinationAddImage(destination,image,nil)
                    guard CGImageDestinationFinalize(destination) else {throw DeskError.photosUnavailable}
                    let movie=try await DemoFixture.make()
                    defer {try? FileManager.default.removeItem(at:movie)}
                    try FileManager.default.copyItem(at:movie,to:root.appendingPathComponent("QA-motion.mov"))
                    try Data("ready".utf8).write(to:root.appendingPathComponent("ready"),options:.atomic)
                } catch { desk.note=error.localizedDescription }
                return
            }
            if startupTest.contains("--angel-picker-ui-test") {
                UserDefaults.standard.removeObject(forKey:WorkspaceStartup.resumeKey)
            }
#endif
            if startupTest.contains("--angel-fast-crop-review-ui-test") {
                do {
                    try await fastCrop.debugInstallReviewFixture()
                    showFastCrop=true
                } catch { desk.note="Fast crop review fixture failed: "+error.localizedDescription }
                return
            }
            if startupTest.contains("--angel-activity-dock-ui-test") {
                // Dedicated disposable fixture: do not wait for unrelated
                // restored crop jobs or the generated video encoder.
                showActivityDock = false
                do {
                    try await desk.debugInstallGestureFixture(usePhoto:true)
                    guard desk.isProjectOpen, !desk.project.clips.isEmpty else { throw DeskError.empty }
                    desk.note = "Workspace update"
                    if startupTest.contains("--angel-held-preview-repair-ui-test") {
                        try await desk.debugHoldPreviewRepairForUITest()
                    }
                    NSLog("Angel activity dock fixture ready")
                } catch {
                    desk.note = "Activity dock fixture failed: " + error.localizedDescription
                    NSLog("Angel activity dock fixture failed: %@", error.localizedDescription)
                }
                return
            }
            if startupTest.contains("--angel-markup-demo") {
                UserDefaults.standard.removeObject(forKey: WorkspaceStartup.resumeKey)
            }
            if startupTest.contains("--angel-startup-private") {
                UserDefaults.standard.removeObject(forKey: WorkspaceStartup.resumeKey)
                WorkspaceStartup.remember(WorkspaceProjects.legacyID)
            } else if startupTest.contains("--angel-startup-resume") || startupTest.contains("--angel-startup-interrupted") {
                UserDefaults.standard.set(true, forKey: WorkspaceStartup.resumeKey)
                WorkspaceStartup.remember(WorkspaceProjects.legacyID)
                // These disposable, independently launched fixtures control
                // only their own legacy opening receipt.
                if let path = try? WorkspaceProjects.folder().appendingPathComponent("opening.json") {
                    if startupTest.contains("--angel-startup-interrupted") {
                        _ = try? ProjectOpenAttempt.begin(WorkspaceProjects.legacyID, at: path)
                    } else if let prior = ProjectOpenAttempt.read(at: path), prior.projectID == WorkspaceProjects.legacyID {
                        try? prior.finish(at: path)
                    }
                }
            }
#endif
            await desk.restore()
            await fastCrop.restore()
#if DEBUG
            if startupTest.contains("--angel-fast-crop-home-demo") {
                if !desk.isProjectOpen && showHomeWhenClosed && fastCrop.batch == nil {
                    showFastCrop = true
                    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("angel-fast-crop-home-ready")
                    try? Data("ready".utf8).write(to: marker, options: .atomic)
                }
            }
            if startupTest.contains("--angel-startup-interrupted") {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("angel-startup-interrupted-ready")
                let legacy = WorkspaceProjects.legacyID
                let before = try? Data(contentsOf: WorkspaceProjects.url(for: legacy))
                var ok = before != nil && desk.interruptedProjectID == legacy &&
                    !desk.isProjectOpen && desk.project.clips.isEmpty && desk.player.currentItem == nil && desk.drafts.isEmpty
                if ok {
                    await desk.openProject(legacy) // explicit manual retry, not automatic startup
                    for _ in 0..<70 {
                        if desk.interruptedProjectID == nil { break }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                    let after = try? Data(contentsOf: WorkspaceProjects.url(for: legacy))
                    ok = desk.isProjectOpen && !desk.project.clips.isEmpty && desk.player.currentItem?.status == .readyToPlay &&
                        desk.interruptedProjectID == nil && before == after
                }
                UserDefaults.standard.removeObject(forKey: WorkspaceStartup.resumeKey)
                try? Data((ok ? "LEGACY_OPEN_RECOVERY_V1" : "failed").utf8).write(to: file, options: .atomic)
            }
            if startupTest.contains("--angel-startup-private") || startupTest.contains("--angel-startup-resume") {
                let resume = startupTest.contains("--angel-startup-resume")
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(resume ? "angel-startup-resume-ready" : "angel-startup-private-ready")
                let fixtureExists = (try? WorkspaceProjects.read(WorkspaceProjects.legacyID))?.clips.isEmpty == false
                let ok = fixtureExists && (resume
                    ? desk.isProjectOpen && !desk.project.clips.isEmpty && desk.player.currentItem != nil
                    : !desk.isProjectOpen && desk.project.clips.isEmpty && desk.player.currentItem == nil && desk.drafts.isEmpty && showHomeWhenClosed)
                // Never leave opt-in enabled after this disposable test.
                if resume { UserDefaults.standard.removeObject(forKey: WorkspaceStartup.resumeKey) }
                try? Data((ok ? "ready" : "failed").utf8).write(to: file, options: .atomic)
            }

            await desk.loadDemoIfRequested()
            desk.markEmptyLaunchIfNeeded()
            if ProcessInfo.processInfo.arguments.contains("--angel-gesture-ui-test") {
                do { try await desk.debugInstallGestureFixture() }
                catch { desk.note = "Gesture fixture failed: " + error.localizedDescription }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-fullscreen-demo") {
                let path = FileManager.default.temporaryDirectory.appendingPathComponent("angel-fullscreen-ready")
                let ok = desk.player.currentItem != nil && !desk.project.clips.isEmpty && PlayerViewportZoom.qualify()
                if ok {
                    showFullscreenPreview = true
                    // Let the actual full-screen surface mount before capture.
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                try? Data((ok && showFullscreenPreview ? "ready" : "failed").utf8).write(to: path, options: .atomic)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-sequence-demo"), let id = desk.activeSequenceID {
                let ready = FileManager.default.temporaryDirectory.appendingPathComponent("angel-sequence-ready")
                if desk.sequences.count == 1 { await desk.duplicateSequence(id, title: "Alternative cut") }
                let ok = desk.sequences.count == 2 && desk.activeSequenceID != id && !desk.project.clips.isEmpty
                try? Data((ok ? "ready" : "failed").utf8).write(to: ready, options: .atomic)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-projects-demo") {
                openProjects()
                let marker = FileManager.default.temporaryDirectory.appendingPathComponent("angel-projects-ready")
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("angel-project-navigation-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok: true, observations: [try await debugProjectNavigation()]) }
                catch { receipt = .init(ok: false, observations: [error.localizedDescription]) }
                if let bytes = try? JSONEncoder().encode(receipt) { try? bytes.write(to: receiptPath, options: .atomic) }
                let ok = receipt.ok && !desk.isProjectOpen && !showHomeWhenClosed && !desk.drafts.isEmpty &&
                    palette.theme == .cuteAngel &&
                    UserDefaults.standard.string(forKey: EditorTheme.storageKey) == EditorTheme.cuteAngel.rawValue
                try? Data((ok ? "ready" : "failed").utf8).write(to: marker, options: .atomic)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-home-demo") {
                openProjects()
                returnHomeFromProjects()
                let marker = FileManager.default.temporaryDirectory.appendingPathComponent("angel-home-ready")
                // This is the private cold-start route, not a second media
                // restore. The preceding navigation fixture already proves
                // reopening/closing the saved project and unchanged bytes.
                let ok = !desk.isProjectOpen && showHomeWhenClosed && palette.theme == .cuteAngel &&
                    desk.project.clips.isEmpty && desk.player.currentItem == nil &&
                    desk.drafts.contains(where: { $0.id == WorkspaceProjects.legacyID }) &&
                    UserDefaults.standard.string(forKey: EditorTheme.storageKey) == EditorTheme.cuteAngel.rawValue
                try? Data((ok ? "ready" : "failed").utf8).write(to: marker, options: .atomic)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-landscape-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-landscape-tools-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-floating-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-floating-restored-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-quick-pocket-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-quick-pocket-restored-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-quick-photo-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-velocity-editor-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-window-min-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-window-max-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-window-dock-demo") ||
                ProcessInfo.processInfo.arguments.contains("--angel-pocket-reorder-demo") {
                let arguments = ProcessInfo.processInfo.arguments
                if arguments.contains("--angel-floating-demo") {
                    floatingTools = true
                    floatingX = 0.65; floatingY = 0; floatingWidth = 0.46; floatingHeight = 0.72
                } else if !arguments.contains("--angel-floating-restored-demo") {
                    floatingTools = false
                }
                landscapeInspectorTab = arguments.contains("--angel-landscape-tools-demo") ? "tools" : "timeline"
                if arguments.contains("--angel-window-min-demo") || arguments.contains("--angel-window-max-demo") ||
                    arguments.contains("--angel-window-dock-demo") || arguments.contains("--angel-pocket-reorder-demo") {
                    if desk.selection == nil, let clip = desk.project.clips.first { desk.choose(clip) }
                }
                if arguments.contains("--angel-window-min-demo") || arguments.contains("--angel-window-max-demo") {
                    floatTools()
                    floatingWindowMode = arguments.contains("--angel-window-min-demo") ? .minimized : .maximized
                } else if arguments.contains("--angel-window-dock-demo") {
                    dockFloatingTools()
                }
                if arguments.contains("--angel-quick-pocket-demo") || arguments.contains("--angel-quick-pocket-restored-demo"),
                   let clip = desk.project.clips.first(where: { desk.asset($0)?.kind == .video && !$0.reversed }),
                   let asset = desk.asset(clip) {
                    if arguments.contains("--angel-quick-pocket-demo") {
                        var configured = QuickPocket(stored: nil)
                        configured.move(.audioMix, to: .colorGrade)
                        quickPocketStored = configured.stored
                        let request = AudioMixRequest(clip: clip, asset: asset)
                        desk.choose(clip)
                        let baseline = desk.project
                        let newGain = (clip.audioEnvelope?.gainPercent ?? 100) == 40 ? 60 : 40
                        await desk.applyQuickGain(request, gainPercent: newGain)
                        if desk.selection?.audioEnvelope?.gainPercent == newGain {
                            await desk.undo(false)
                            if desk.project == baseline, let restored = desk.selection,
                               let original = desk.asset(restored) {
                                quickTool(.audioMix, clip: restored, asset: original)
                            }
                        }
                    } else {
                        desk.choose(clip)
                        quickTool(.audioMix, clip: clip, asset: asset)
                    }
                }
                if arguments.contains("--angel-quick-photo-demo") {
                    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("angel-quick-photo-" + UUID().uuidString + ".png")
                    defer { try? FileManager.default.removeItem(at: fixture) }
                    do {
                        try DebugRenderSmoke.fixture(to: fixture)
                        await desk.importFiles([fixture])
                        if let clip = desk.selection, let asset = desk.asset(clip), asset.kind == .image {
                            quickTool(.trimDuration, clip: clip, asset: asset)
                        }
                    } catch { desk.note = error.localizedDescription }
                }
                if arguments.contains("--angel-velocity-editor-demo"),
                   let clip = desk.project.clips.first(where: { desk.asset($0)?.kind == .video && !$0.reversed }),
                   let plan = VelocityPreset.pulse.plan(sourceDuration: clip.sourceDurationTicks) {
                    desk.choose(clip)
                    let before = desk.project
                    await desk.applyVelocity(clip, plan: plan)
                    if desk.selection?.velocityPlan == plan {
                        await desk.undo(false)
                        if desk.project == before, let restored = desk.selection {
                            // Reapply through the normal editor transaction;
                            // this proves both Undo and an actual native graph.
                            await desk.applyVelocity(restored, plan: plan)
                            if let edited = desk.selection, edited.velocityPlan == plan {
                                openVelocity(edited, inline: true)
                            }
                        }
                    }
                }
                if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
                        let diagnostic = FileManager.default.temporaryDirectory.appendingPathComponent("angel-landscape-error")
                        try? Data(error.localizedDescription.utf8).write(to: diagnostic, options: .atomic)
                    }
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-settings-demo") {
                showSettings = true
                let marker = FileManager.default.temporaryDirectory.appendingPathComponent("angel-settings-ready")
                let ok = showSettings && palette.theme == .cuteAngel &&
                    UserDefaults.standard.string(forKey: EditorTheme.storageKey) == EditorTheme.cuteAngel.rawValue
                try? Data((ok ? "ready" : "failed").utf8).write(to: marker, options: .atomic)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-scan-ui-smoke") {
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("angel-scan-ui-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                var observations: [String] = []
                var stage = "motion scan"
                do {
                    observations.append(try await desk.debugBackgroundScan())
                    stage = "crop"; observations.append(try await desk.debugBackgroundCrop())
                    stage = "import"; observations.append(try await desk.debugBackgroundImport())
                    stage = "movie export"; observations.append(try await desk.debugBackgroundMovieExport())
                    stage = "direct timeline"; observations.append(try await desk.debugDirectTimeline())
                    stage = "sequences"; observations.append(try await desk.debugSequenceWorkspace())
                    stage = "creator shelf"; observations.append(try await desk.debugCreatorShelfHost())
                    stage = "backup"; observations.append(try await desk.debugBackupCheckHost())
                    receipt = .init(ok: true, observations: observations)
                } catch {
                    receipt = .init(ok: false, observations: observations + [stage + ": " + error.localizedDescription])
                }
                if let bytes = try? JSONEncoder().encode(receipt) { try? bytes.write(to: receiptPath, options: .atomic) }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-framing-demo"),
               let clip=desk.project.clips.first(where:{ desk.asset($0)?.kind == .video }),
               let asset=desk.asset(clip) {
                desk.choose(clip); openFraming(clip,asset:asset)
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-slider-ui-test") ||
                ProcessInfo.processInfo.arguments.contains("--angel-export-stability-ui-test") {
                do {
                    let file = try RetouchQualification.groupFixture()
                    sliderFixture = file
                    studio = StudioRequest(assetURL: file.url)
                } catch { desk.note = error.localizedDescription }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-photo-switch-ui-test") {
                do {
                    let file=try RetouchQualification.groupFixture()
                    debugPhotoSwitchFixture=file
                    studio=StudioRequest(assetURL:file.url)
                } catch { desk.note=error.localizedDescription }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-photo-demo"),
               let asset = desk.project.assets.first(where: { $0.kind == .video && $0.filename.hasPrefix("Synthetic-Arcade-") }),
               let url = try? MediaPipeline.mediaURL(for: asset) {
                studio = StudioRequest(assetURL: url, frameTime: 1.5)
            }
            if ProcessInfo.processInfo.arguments.contains("--zxc-smoke") {
                await DebugRenderSmoke.run()
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-export-studio-smoke") {
                let path = FileManager.default.temporaryDirectory.appendingPathComponent("angel-export-studio-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok:true,observations:[try await DebugExportStudioSmoke.run()]) }
                catch { receipt = .init(ok:false,observations:[error.localizedDescription]) }
                if let data = try? JSONEncoder().encode(receipt) { try? data.write(to:path,options:.atomic) }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-speed-smoke") {
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("angel-speed-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok: true, observations: [try await DebugSpeedSmoke.run()]) }
                catch { receipt = .init(ok: false, observations: [error.localizedDescription]) }
                if let bytes = try? JSONEncoder().encode(receipt) { try? bytes.write(to: receiptPath, options: .atomic) }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-clean-plate-smoke") {
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("angel-clean-plate-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok: true, observations: [try await DebugCleanPlateSmoke.run()]) }
                catch { receipt = .init(ok: false, observations: [error.localizedDescription]) }
                if let bytes = try? JSONEncoder().encode(receipt) { try? bytes.write(to: receiptPath, options: .atomic) }
            }
            if ProcessInfo.processInfo.arguments.contains("--angel-privacy-smoke") {
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("angel-privacy-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok: true, observations: [try await DebugPrivacySmoke.run()]) }
                catch { receipt = .init(ok: false, observations: [error.localizedDescription]) }
                if let bytes = try? JSONEncoder().encode(receipt) { try? bytes.write(to: receiptPath, options: .atomic) }
            }
            if ProcessInfo.processInfo.arguments.contains("--zxc-highlight-smoke") {
                await DebugHighlightSmoke.run()
            }
            // Run the V11 encoded audio qualification in its own disposable
            // process, after the unchanged cumulative native smoke. This keeps
            // fixture lifetime independent from the prior OCR/export workload.
            if ProcessInfo.processInfo.arguments.contains("--zxc-audio-smoke") {
                DebugHighlightSmoke.stage("audio mix: encoded fixture")
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-audio-mix-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do {
                    receipt = DebugHighlightSmoke.Receipt(ok: true, observations: [try await DebugAudioMixSmoke.run()])
                } catch {
                    receipt = DebugHighlightSmoke.Receipt(ok: false, observations: [error.localizedDescription])
                }
                if let bytes = try? JSONEncoder().encode(receipt) {
                    try? bytes.write(to: receiptPath, options: .atomic)
                }
            }
            // Genuine, fixture-only tool screenshot. The normal editor never
            // sees this flag in Release and opening the sheet does not alter UI
            // behavior beyond the same user-facing selection/apply APIs.
            if ProcessInfo.processInfo.arguments.contains("--zxc-mix-demo"),
               let clip = desk.project.clips.first(where: { desk.asset($0)?.kind == .audio }),
               let asset = desk.asset(clip), clip.sourceDurationTicks >= 1_500 {
                DebugHighlightSmoke.stage("audio mix: native editor controls")
                desk.choose(clip)
                await desk.applyAudioMix(AudioMixRequest(clip: clip, asset: asset), gainPercent: 72,
                                         fadeInTicks: 600, fadeOutTicks: 900)
                if let mixed = desk.selection, mixed.id == clip.id, mixed.audioEnvelope?.gainPercent == 72 {
                    toolGroup = .audio
                    audioMixRequest = AudioMixRequest(clip: mixed, asset: asset)
                    let marker = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-mix-demo-ready")
                    try? Data("ready".utf8).write(to: marker, options: .atomic)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--zxc-key-smoke") {
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-green-screen-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do { receipt = .init(ok: true, observations: [try await DebugGreenScreenSmoke.run(),try await DebugSubjectMatteSmoke.run()]) }
                catch { receipt = .init(ok: false, observations: [error.localizedDescription]) }
                if let bytes = try? JSONEncoder().encode(receipt) {
                    try? bytes.write(to: receiptPath, options: .atomic)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--zxc-grade-smoke") {
                DebugHighlightSmoke.stage("color grade: native fixture")
                let receiptPath = FileManager.default.temporaryDirectory.appendingPathComponent("zxc-color-grade-receipt.json")
                let receipt: DebugHighlightSmoke.Receipt
                do {
                    receipt = DebugHighlightSmoke.Receipt(ok: true, observations: [try await DebugColorGradeSmoke.run()])
                } catch {
                    receipt = DebugHighlightSmoke.Receipt(ok: false, observations: [error.localizedDescription])
                }
                if let bytes = try? JSONEncoder().encode(receipt) {
                    try? bytes.write(to: receiptPath, options: .atomic)
                }
            }
            // Open the normal Color Grade sheet for a real demo source. Its
            // DEBUG sample task signals readiness only after both actual
            // thumbnail comparisons have rendered; no fixture edit is saved.
            if ProcessInfo.processInfo.arguments.contains("--zxc-grade-demo"),
               let clip = desk.project.clips.first(where: { desk.asset($0)?.kind == .video && !$0.reversed }),
               let asset = desk.asset(clip) {
                DebugHighlightSmoke.stage("color grade: native editor controls")
                desk.choose(clip)
                toolGroup = .frame
                colorGradeRequest = ColorGradeRequest(clip: clip, asset: asset)
            }
#endif
        }
        .onDisappear { desk.pausePreview() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { desk.pausePreview() }
            if phase == .active {
                desk.refreshBeatGuide(); desk.refreshMovieReceipts()
                backgroundMovie.refresh()
                if !backgroundMovie.running { fastCrop.resumeIfForeground() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
            if backgroundMovie.running {
                backgroundMovie.cancel(reason:"Background export stopped to protect available memory. Use regular Export to retry.")
            }
        }
        .onChange(of: desk.isProjectOpen) { _, open in
            if !open {
                pickingFiles = false; pickingPhotos = false; pickerEpoch = nil; firstImportIntent = nil
                photosItems = []; trimming = nil; durationPhoto = nil; inlineDurationPhoto = nil; inlineAudioMix = nil; inlineVelocity = nil; sheetVelocity = nil; framing = nil; audioMixRequest = nil; colorGradeRequest = nil; timedEffectRequest = nil; greenScreenRequest = nil; privacyMaskRequest = nil; subjectRequest=nil; cleanPlateRequest = nil
                highlightTask?.cancel(); captionTask?.cancel(); beatTask?.cancel(); cropTask?.cancel()
            }
        }
        .onChange(of: desk.selectedID) { _, _ in
            if inlineDurationPhoto?.id != desk.selectedID { inlineDurationPhoto = nil }
            if inlineAudioMix?.id != desk.selectedID { inlineAudioMix = nil }
            if inlineVelocity?.id != desk.selectedID { inlineVelocity = nil }
            if sheetVelocity?.id != desk.selectedID { sheetVelocity = nil }
            if !availableGroups.contains(toolGroup) { toolGroup = .edit }
        }
        .onChange(of: desk.selection) { _, current in
            if let clip = inlineDurationPhoto, clip != current { inlineDurationPhoto = nil }
            if let request = inlineAudioMix, request.clip != current { inlineAudioMix = nil }
            if let clip = inlineVelocity, clip != current { inlineVelocity = nil }
            if let clip = sheetVelocity, clip != current { sheetVelocity = nil }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.movie, .audio, .image], allowsMultipleSelection: true) { result in
            guard let epoch = pickerEpoch, desk.workspaceEpoch == epoch, desk.isProjectOpen else { return }
            let intent = firstImportIntent
            pickerEpoch = nil; firstImportIntent = nil
            switch result {
            case .success(let urls): Task {
                guard desk.workspaceEpoch == epoch else { return }
                await desk.prepareFiles(urls, firstImport: intent)
            }
            case .failure(let error):
                let e = error as NSError
                if !(e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError) { desk.note = error.localizedDescription }
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photosItems, maxSelectionCount: 12,
                      selectionBehavior: .ordered, matching: .any(of: [.images, .videos]),
                      preferredItemEncoding: .current)
        // A system picker may publish its selection before or after changing
        // isPresented. Mutating its selection while it still owns the
        // presentation can invalidate the platform view. Consume once after
        // both events, independent of their order.
        .onChange(of: photosItems) { _, _ in consumePhotosAfterDismissal() }
        .onChange(of: pickingPhotos) { _, visible in
            if !visible { consumePhotosAfterDismissal() }
        }
        .sheet(isPresented: $showWorkspaceTasks, onDismiss: {
            let action = afterTaskPanel
            afterTaskPanel = nil
            action?()
        }) { taskPanel }
        .sheet(isPresented: $showBeatWorkshop) {
            NavigationStack {
                ScrollView { beatWorkshopContent.padding(12) }
                    .navigationTitle("Cut to beats").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { showBeatWorkshop = false } } }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented: $showSettings) {
            EditorSettings()
        }
        .fullScreenCover(isPresented: $showFullscreenPreview) {
            FullScreenEditorPlayer(player: desk.player, aspect: previewAspect, duration: desk.length,
                                   seekPending: desk.seekPending,
                                   captions: showCaptions ? desk.captionTimeline : nil, style: captionStyle,
                                   seek: { seekTimeline($0) }, dismiss: { showFullscreenPreview = false },
                                   retryPreview:{Task{await desk.retryPreview()}}, cancelRecovery:desk.cancelCompatiblePreview, playbackFailed: desk.previewFailed,
                                   recoveringPreview: desk.recoveringPreview, play: desk.playPreview, pause: desk.pausePreview, pendingPlay: desk.previewPlayIntent != nil, zoom: $previewZoom)
        }
        .onChange(of: desk.workspaceEpoch) { _, _ in
            showFullscreenPreview = false; showBeatWorkshop = false; previewZoom = .init()
        }
        .sheet(isPresented: $showProjectMedia) {
            NavigationStack {
                List {
                    ForEach(desk.project.assets.filter { $0.kind != .subjectMatte && (mediaQuery.isEmpty || $0.filename.localizedStandardContains(mediaQuery)) }) { asset in
                        Button {
                            let epoch = desk.workspaceEpoch
                            showProjectMedia = false
                            Task { await desk.addExistingAsset(asset.id, epoch: epoch) }
                        } label: {
                            Label(asset.filename, systemImage: asset.kind == .audio ? "waveform" : asset.kind == .image ? "photo" : "film")
                                .frame(minHeight: 44)
                        }.disabled(desk.busy != nil)
                    }
                }
                .searchable(text: $mediaQuery)
                .navigationTitle("Project media")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { showProjectMedia = false } } }
            }.presentationDetents([.medium, .large])
        }
        .sheet(item: $sequenceDialog) { dialog in
            NavigationStack {
                Form { TextField("Sequence name", text: $sequenceTitle) }
                    .navigationTitle(dialog.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sequenceDialog = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save") {
                                let title = sequenceTitle
                                sequenceDialog = nil
                                Task {
                                    switch dialog {
                                    case .create: await desk.createSequence(title: title)
                                    case .rename(let id): await desk.renameSequence(id, title: title)
                                    case .duplicate(let id): await desk.duplicateSequence(id, title: title)
                                    }
                                }
                            }.disabled(sequenceTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
            }.presentationDetents([.medium])
        }
        .confirmationDialog("Remove sequence?", isPresented: Binding(get: { pendingSequenceRemoval != nil },
            set: { if !$0 { pendingSequenceRemoval = nil } }), titleVisibility: .visible) {
                if let sequence = pendingSequenceRemoval {
                    Button("Remove sequence", role: .destructive) {
                        pendingSequenceRemoval = nil
                        Task { await desk.removeSequence(sequence.id) }
                    }
                }
                Button("Cancel", role: .cancel) { pendingSequenceRemoval = nil }
            } message: { Text("Other sequences and original media will remain.") }
        .sheet(item: $desk.backupCheck) { request in
            NavigationStack {
                BackupPreflightPanel(document: request.document, title: request.title) { report in
                    desk.backupCheck = nil
                    Task { await desk.createBackup(request, report: report) }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { desk.backupCheck = nil }
                    }
                }
            }
        }
        .fullScreenCover(item: $studio) { request in
            PhotoStudio(request: request, addToTimeline: studioAppender,
                        saveAsProject: desk.project.clips.isEmpty)
        }
        .sheet(item: $trimming) { clip in
            let epoch = desk.workspaceEpoch
            TrimPanel(clip: clip, assetDuration: desk.asset(clip)?.durationTicks ?? clip.sourceStartTicks + clip.sourceDurationTicks) { start, end, ripple in
                Task {
                    guard desk.workspaceEpoch == epoch else { return }
                    await desk.trim(clip, start: start, end: end, ripple: ripple)
                }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $durationPhoto) { clip in
            let epoch = desk.workspaceEpoch
            PhotoDurationPanel(clip: clip) { duration in
                Task {
                    guard desk.workspaceEpoch == epoch else { return }
                    await desk.photoDuration(clip, duration: duration)
                }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $framing) { request in
            RegionEditor(clip: request.clip, asset: request.asset,
                         canvasSize: EditingSize(width:request.source.canvasWidth,height:request.source.canvasHeight),
                         initialLayout: request.cropReview?.layout) { layout in
                Task {
                    if let review = request.cropReview { await desk.applyReviewedCrop(review, layout: layout) }
                    else { await desk.applyFraming(request.source, layout: layout) }
                }
            }.preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showBackgroundMovies) {
            BackgroundMoviePanel(queue:backgroundMovie,
                                 resumeStaged:{ desk.resumeStagedMovies(backgroundMovie,crops:fastCrop,foreground:scenePhase == .active) },
                                 isCurrent:{ desk.matchesBackgroundMovie($0) })
                .presentationDetents([.medium,.large])
        }
        .sheet(isPresented: $showFastCrop, onDismiss: {
            if let url=fastCropEditSource {
                fastCropEditSource=nil
                openPhotoStudio(StudioRequest(assetURL:url))
            }
        }) {
            FastCropPanel(queue: fastCrop, allowsNewWork: !backgroundMovie.running, editSource: { url in
                fastCropEditSource=url
                showFastCrop=false
            }).presentationDetents([.medium,.large])
        }
        .sheet(item: $sheetVelocity) { clip in
            let epoch = desk.workspaceEpoch
            if let plan = velocityPlan(for: clip) {
                ScrollView {
                    VelocityEditorPanel(plan: plan, cancel: { sheetVelocity = nil }, apply: { value in
                        sheetVelocity = nil
                        Task {
                            guard desk.workspaceEpoch == epoch else { return }
                            await desk.applyVelocity(clip, plan: value)
                        }
                    }).padding(12)
                }.presentationDetents([.medium, .large]).preferredColorScheme(.dark)
            }
        }
        .sheet(item: $audioMixRequest) { request in
            AudioMixPanel(request: request) { gain, fadeIn, fadeOut in
                Task { await desk.applyAudioMix(request, gainPercent: gain,
                                                fadeInTicks: fadeIn, fadeOutTicks: fadeOut) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $greenScreenRequest) { request in
            GreenScreenPanel(request: request) { settings in
                Task { await desk.applyGreenScreen(request, settings: settings) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $privacyMaskRequest) { request in
            PrivacyMaskPanel(request: request) { mask in
                Task { await desk.applyPrivacyMask(request, mask: mask) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item:$subjectRequest) { request in
            let epoch=desk.workspaceEpoch
            VideoSubjectPanel(request:request,backgrounds:desk.project.assets) { url,background in
                await desk.applySubjectCutout(request,url:url,background:background,epoch:epoch)
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $cleanPlateRequest) { request in
            CleanPlatePanel(request: request) { plate in
                Task { await desk.applyCleanPlate(request, plate: plate) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $colorGradeRequest) { request in
            ColorGradePanel(request: request) { grade in
                Task { await desk.applyColorGrade(request, grade: grade) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $timedEffectRequest) { request in
            TimedPicturePanel(request: request) { effects in
                Task { await desk.applyPictureEffects(request, effects: effects) }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $desk.highlightReview) { request in
            let epoch = desk.workspaceEpoch
            HighlightReview(request: request) { updated, ids in
                Task {
                    guard desk.workspaceEpoch == epoch else { return }
                    await desk.appendHighlights(updated, ids: ids)
                }
            }.preferredColorScheme(.dark)
        }
        .sheet(item: $desk.captionReview) { request in
            let epoch = desk.workspaceEpoch
            CaptionReview(request: request) { cues in
                Task {
                    guard desk.workspaceEpoch == epoch else { return }
                    await desk.applyCaptions(request, cues: cues)
                }
            }.preferredColorScheme(.dark)
        }
        .environment(\.soundShelfInsertion,soundInsertion)

    }

    private var soundInsertion: SoundShelfInsertion? {
        guard desk.isProjectOpen,let sequenceID=desk.activeSequenceID else{return nil}
        let epoch=desk.workspaceEpoch
        return SoundShelfInsertion { [weak host=desk] url in
            guard let host else{throw CancellationError()}
            try await host.importShelfSound(url,epoch:epoch,sequenceID:sequenceID)
        }
    }

    private var studioAppender: ((URL) async throws -> Void)? {
        guard desk.isProjectOpen else { return nil }
        let epoch = desk.workspaceEpoch
        return { url in try await desk.importStudioPhoto(url, epoch: epoch) }
    }

    /// Keep all controls in the safe-area inspector. Use the trailing edge
    /// on a wide landscape; the compact row is only a narrow/short fallback.
    private func landscapeCommandRail(vertical: Bool) -> some View {
        Group {
            if vertical {
                VStack(spacing: 2) {
                    landscapeProjectsButton
                    landscapeImportButton
                    workspaceTaskButton
                    Spacer(minLength: 0)
                    VStack(spacing: 0) { undoButton; redoButton }
                        .modifier(EditorGlass(radius: 9))
                    compactWorkspaceMenu
                }.frame(width: 44)
            } else {
                HStack(spacing: 0) {
                    landscapeProjectsButton
                    landscapeImportButton
                    workspaceTaskButton
                    Spacer(minLength: 0)
                    historyButtons
                    compactWorkspaceMenu
                }
            }
        }.accessibilityIdentifier("workspace.landscape.commands")
    }

    private var landscapeProjectsButton: some View {
        Button(action: openProjects) {
            Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("Back to Projects")
    }

    private var landscapeImportButton: some View {
        Menu { importOptions } label: {
            Image(systemName: "plus").font(.headline)
                .frame(width: 44, height: 44).contentShape(Rectangle()).foregroundStyle(palette.mint)
        }.buttonStyle(.plain).accessibilityLabel("Add media from Photos, Files or Photo studio")
    }

    private var compactWorkspaceMenu: some View {
        Menu {
            Button("Pause playback", systemImage: "pause.fill") { desk.pausePreview() }
            Button("Home", systemImage: "house") { openProjects(); returnHomeFromProjects() }
            Button("Projects", systemImage: "square.stack", action: openProjects)
            Button("Settings", systemImage: "gearshape") { showSettings = true }
            Section("Angel Touch workspace") {
                canvasMenu
                Button(landscapeFocusPreview ? "Restore workspace" : "Enlarge preview",
                       systemImage: "arrow.up.left.and.arrow.down.right") { landscapeFocusPreview.toggle() }
                Button("Swap panels", systemImage: "arrow.left.arrow.right") { previewOnRight.toggle() }
                Button(floatingTools ? "Dock tools" : "Float tools", systemImage: "rectangle.split.2x1") {
                    if floatingTools { dockFloatingTools() } else { floatTools() }
                }.disabled(desk.selection == nil && !floatingTools)
                Button("Reset layout", systemImage: "rectangle.split.2x1") {
                    landscapeSplit = 0.45; previewOnRight = false
                    landscapeFocusPreview = false; landscapeInspectorTab = "timeline"
                    floatingTools = false; floatingWindowMode = .normal; toolsDockedBesideTimeline = false
                    floatingX = 0.65; floatingY = 0; floatingWidth = 0.46; floatingHeight = 0.72
                }
            }
            Menu("Export", systemImage: "square.and.arrow.up") { exportCommands }.disabled(count == 0)
        } label: {
            Image(systemName: "ellipsis.circle").font(.title2)
                .frame(width: 44, height: 44).contentShape(Rectangle())
                .foregroundStyle(Color.primary)
        }.buttonStyle(.plain).accessibilityLabel("Workspace menu")
            .accessibilityValue(Text(readyExportLabel ?? ""))
            .accessibilityIdentifier("workspace.menu")
    }

    private var landscapeWorkspace: some View {
        GeometryReader { area in
            let canFloat = desk.selection != nil && area.size.width >= 560 && area.size.height >= 190
            let floating = floatingTools && !landscapeFocusPreview && canFloat ?
                FloatingInspectorLayout(containerWidth: Double(area.size.width),
                                        containerHeight: Double(area.size.height),
                                        horizontal: floatingX, vertical: floatingY,
                                        widthFraction: floatingWidth, heightFraction: floatingHeight) : nil
            ZStack {
                if landscapeFocusPreview {
                    landscapePreview(available: area.size)
                        .overlay(alignment: .topTrailing) {
                            Button { landscapeFocusPreview = false } label: {
                                Image(systemName: "rectangle.split.2x1").frame(width: 44, height: 44)
                                    .modifier(EditorGlass(radius: 9))
                            }.buttonStyle(.plain).accessibilityLabel("Restore workspace")
                        }
                } else {
                    LandscapeDock(fraction: $landscapeSplit, previewOnRight: previewOnRight) { size in
                        landscapePreview(available: size)
                    } inspector: {
                        landscapeInspector(toolsFloating: floating != nil, canFloat: canFloat)
                    }
                }
                if let floating {
                    let split = LandscapeWorkspaceLayout(containerWidth: Double(area.size.width),
                                                         previewFraction: landscapeSplit)
                    let divider = split.map { previewOnRight ? $0.inspectorWidth : $0.previewWidth + LandscapeWorkspaceLayout.dividerWidth }
                    FloatingInspector(base: floating, commit: { saveFloatingLayout($0, previous: floating) },
                                      dock: dockFloatingTools, close: closeFloatingTools,
                                      divider: divider, inspectorOnRight: !previewOnRight,
                                      mode: $floatingWindowMode, magnet: $magneticDock) {
                        toolShelf(landscapeGrid: true)
                        if !desk.captionTimeline.isEmpty { captionControls }
                    }
                    .zIndex(1)
                }
            }
#if DEBUG
            .task(id: "\(area.size.width)x\(area.size.height)-\(landscapeInspectorTab)-\(count)-\(desk.selectedID?.uuidString ?? "none")-\(landscapeFocusPreview)-\(floatingTools)-\(floatingWindowMode)-\(toolsDockedBesideTimeline)-\(floatingX)-\(floatingY)-\(floatingWidth)-\(floatingHeight)-\(quickPocketStored)-\(inlineAudioMix?.id.uuidString ?? "none")-\(inlineDurationPhoto?.id.uuidString ?? "none")-\(inlineVelocity?.id.uuidString ?? "none")") {
                let args = ProcessInfo.processInfo.arguments
                if count > 0, desk.selection != nil {
                    if args.contains("--angel-window-min-demo"), floating != nil, floatingWindowMode == .minimized {
                        await markLandscapeReady("angel-window-min-ready", size: area.size)
                    }
                    if args.contains("--angel-window-max-demo"), floating != nil, floatingWindowMode == .maximized {
                        await markLandscapeReady("angel-window-max-ready", size: area.size)
                    }
                    if args.contains("--angel-window-dock-demo"), floating == nil, toolsDockedBesideTimeline {
                        await markLandscapeReady("angel-window-dock-ready", size: area.size)
                    }
                    if args.contains("--angel-pocket-reorder-demo"), !floatingTools {
                        await markLandscapeReady("angel-pocket-reorder-ready", size: area.size)
                    }
                }
                if let floating, count > 0, desk.selection != nil,
                   args.contains("--angel-floating-demo") || args.contains("--angel-floating-restored-demo") {
                    let restored = args.contains("--angel-floating-restored-demo")
                    let name = restored ? "angel-floating-restored-ready" : "angel-floating-ready"
                    let expected = FloatingInspectorLayout(containerWidth: Double(area.size.width),
                        containerHeight: Double(area.size.height), horizontal: 0.20, vertical: 0.40,
                        widthFraction: 0.39, heightFraction: 0.66)
                    let saved = abs(floatingX - 0.20) < 1e-8 && abs(floatingY - 0.40) < 1e-8 &&
                        abs(floatingWidth - 0.39) < 1e-8 && abs(floatingHeight - 0.66) < 1e-8
                    // Capture only when the actual displayed geometry matches.
                    // Relaunch deliberately must not write new preferences.
                    if saved, let expected, floating == expected {
                        await markLandscapeReady(name, size: area.size)
                    } else if !restored && !saved {
                        floatingX = 0.20; floatingY = 0.40
                        floatingWidth = 0.39; floatingHeight = 0.66
                    }
                }
                if args.contains("--angel-velocity-editor-demo"), let clip = inlineVelocity,
                   desk.selection == clip, clip.velocityPlan != nil, desk.player.currentItem != nil,
                   effectiveLandscapeTab == "timeline", !floatingTools, !landscapeFocusPreview {
                    await markLandscapeReady("angel-velocity-editor-ready", size: area.size)
                }
                if args.contains("--angel-quick-photo-demo"), let clip = inlineDurationPhoto,
                   desk.selection == clip, desk.asset(clip)?.kind == .image,
                   effectiveLandscapeTab == "timeline", !floatingTools, !landscapeFocusPreview {
                    await markLandscapeReady("angel-quick-photo-ready", size: area.size)
                }
                if args.contains("--angel-quick-pocket-demo") || args.contains("--angel-quick-pocket-restored-demo") {
                    let restored = args.contains("--angel-quick-pocket-restored-demo")
                    let expected = Array(QuickPocket.defaults.dropLast(2)) + [.audioMix, .colorGrade]
                    if let request = inlineAudioMix, desk.selection == request.clip,
                       !floatingTools, !landscapeFocusPreview, effectiveLandscapeTab == "timeline",
                       QuickPocket(stored: quickPocketStored).tools == Array(expected) {
                        await markLandscapeReady(restored ? "angel-quick-pocket-restored-ready" : "angel-quick-pocket-ready", size: area.size)
                    }
                }
                if ProcessInfo.processInfo.arguments.contains("--angel-landscape-demo") ||
                    ProcessInfo.processInfo.arguments.contains("--angel-landscape-tools-demo") {
                    let toolsRequested = ProcessInfo.processInfo.arguments.contains("--angel-landscape-tools-demo")
                    let name = toolsRequested ? "angel-landscape-tools-ready" : "angel-landscape-ready"
                    let matching = toolsRequested ? (landscapeInspectorTab == "tools" && desk.selection != nil)
                                                   : landscapeInspectorTab == "timeline"
                    if area.size.width > area.size.height, area.size.width >= 500, count > 0,
                       matching, !landscapeFocusPreview,
                       LandscapeWorkspaceLayout(containerWidth: Double(area.size.width), previewFraction: landscapeSplit) != nil {
                        await markLandscapeReady(name, size: area.size)
                    }
                }
            }
#endif
        }
    }

#if DEBUG
    /// The actual UIKit scene and the visible workspace must agree before
    /// simctl's physical display raster can be normalized.
    private func markLandscapeReady(_ name: String, size: CGSize) async {
        guard size.width >= 500, size.width > size.height, size.height > 0 else { return }
        for _ in 0..<20 {
            guard !Task.isCancelled else { return }
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
               scene.interfaceOrientation == .landscapeRight {
                let marker = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                try? Data("landscapeRight \(size.width)x\(size.height)".utf8)
                    .write(to: marker, options: .atomic)
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
#endif

    private func landscapePreview(available: CGSize) -> some View {
        // The global command bar owns Add/Canvas. Keep playback and scrubbing
        // inside this independent pane; never scroll them away with the timeline.
        ScrollView {
            previewWorkspace(height: max(72, available.height - 100),
                             compactTransport: true, showControls: false, showCaptionControls: false)
        }
        .scrollIndicators(.hidden)
    }

    private var effectiveLandscapeTab: String {
        desk.selection != nil && landscapeInspectorTab == "tools" ? "tools" : "timeline"
    }

    private func saveFloatingLayout(_ layout: FloatingInspectorLayout, previous: FloatingInspectorLayout) {
        let current = FloatingInspectorPlacement(horizontal: floatingX, vertical: floatingY,
            widthFraction: floatingWidth, heightFraction: floatingHeight)
        let next = current.committing(from: previous, to: layout)
        if current.horizontal != next.horizontal { floatingX = next.horizontal }
        if current.vertical != next.vertical { floatingY = next.vertical }
        if current.widthFraction != next.widthFraction { floatingWidth = next.widthFraction }
        if current.heightFraction != next.heightFraction { floatingHeight = next.heightFraction }
    }

    private func floatTools() {
        guard desk.selection != nil else { return }
        floatingTools = true; landscapeFocusPreview = false
        floatingWindowMode = .normal; toolsDockedBesideTimeline = false
        landscapeInspectorTab = "tools"
    }

    private func dockFloatingTools() {
        floatingTools = false; landscapeFocusPreview = false
        floatingWindowMode = .normal; toolsDockedBesideTimeline = true
        landscapeInspectorTab = "tools"
    }

    private func closeFloatingTools() {
        floatingTools = false; floatingWindowMode = .normal
        toolsDockedBesideTimeline = false; landscapeInspectorTab = "timeline"
    }

    private var dockedToolPair: some View {
        GeometryReader { area in
            if area.size.width >= 480 {
                HStack(spacing: 4) {
                    ScrollView { timelineCard(compact: true) }
                        .frame(maxWidth: .infinity)
                    Rectangle().fill(palette.hairline).frame(width: 1)
                    ScrollView {
                        toolShelf(landscapeGrid: true)
                        if !desk.captionTimeline.isEmpty { captionControls }
                    }
                        .frame(maxWidth: .infinity)
                }
            } else if area.size.height >= 150 {
                VStack(spacing: 4) {
                    ScrollView { timelineCard(compact: true) }
                        .frame(height: max(72, area.size.height * 0.48))
                    Rectangle().fill(palette.hairline).frame(height: 1)
                    ScrollView {
                        toolShelf(landscapeGrid: true)
                        if !desk.captionTimeline.isEmpty { captionControls }
                    }
                }
            } else {
                // In a transient short window (e.g. active progress bar), use
                // the existing tab instead of creating two unusable panes.
                ScrollView {
                        toolShelf(landscapeGrid: true)
                        if !desk.captionTimeline.isEmpty { captionControls }
                    }
            }
        }.accessibilityIdentifier("workspace.docked.tools")
    }

    private func landscapeInspector(toolsFloating: Bool, canFloat: Bool) -> some View {
        GeometryReader { area in
            if LandscapeWorkspaceLayout.usesTrailingCommands(width: Double(area.size.width),
                                                               height: Double(area.size.height)) {
                HStack(spacing: 4) {
                    landscapeInspectorContent(toolsFloating: toolsFloating, canFloat: canFloat)
                    landscapeCommandRail(vertical: true)
                }
            } else {
                VStack(spacing: 5) {
                    landscapeCommandRail(vertical: false)
                    landscapeInspectorContent(toolsFloating: toolsFloating, canFloat: canFloat)
                }
            }
        }
    }

    private func landscapeInspectorContent(toolsFloating: Bool, canFloat: Bool) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 5) {
                landscapeTab("Timeline", icon: "film.stack", value: "timeline", forceActive: toolsFloating)
                if toolsFloating {
                    Button(action: dockFloatingTools) {
                        Label("Dock tools", systemImage: "rectangle.split.2x1")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(.plain)
                } else {
                    landscapeTab("Tools", icon: "slider.horizontal.3", value: "tools")
                    if canFloat {
                        Button(action: floatTools) {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.mint)
                                .frame(width: 44, height: 44)
                                .background(palette.panel, in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                            .accessibilityLabel("Detach tools into a floating window")
                            .accessibilityIdentifier("workspace.floatTools")
                    }
                }
            }
            if toolsDockedBesideTimeline && !toolsFloating && desk.selection != nil &&
                inlineVelocity == nil && inlineDurationPhoto == nil && inlineAudioMix == nil {
                dockedToolPair
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        if let clip = inlineVelocity, desk.selection == clip, let plan = velocityPlan(for: clip) {
                        let epoch = desk.workspaceEpoch
                        VelocityEditorPanel(plan: plan, cancel: { inlineVelocity = nil }, apply: { value in
                            inlineVelocity = nil
                            Task {
                                guard desk.workspaceEpoch == epoch else { return }
                                await desk.applyVelocity(clip, plan: value)
                            }
                        }).id("quick-control")
                    } else if let clip = inlineDurationPhoto, desk.selection == clip {
                        inlineDurationCard(clip).id("quick-control")
                    } else if let mix = inlineAudioMix, desk.selection == mix.clip {
                        InlineVolume(clip: mix.clip, cancel: { inlineAudioMix = nil },
                            apply: { gain in
                                inlineAudioMix = nil
                                Task { await desk.applyQuickGain(mix, gainPercent: gain) }
                            },
                            advanced: {
                                inlineAudioMix = nil; audioMixRequest = mix
                            }).id("quick-control")
                    }
                    if effectiveLandscapeTab == "tools" && !toolsFloating {
                        toolShelf(landscapeGrid: true)
                        if !desk.captionTimeline.isEmpty { captionControls }
                    } else {
                        timelineCard(compact: inlineDurationPhoto != nil || inlineAudioMix != nil || inlineVelocity != nil)
                    }
                }.scrollIndicators(.visible)
                .onChange(of: inlineVelocity?.id ?? inlineDurationPhoto?.id ?? inlineAudioMix?.id) { _, value in
                    if value != nil { reader.scrollTo("quick-control", anchor: .top) }
                }
            }
            }
            if let clip = desk.selection, let asset = desk.asset(clip) {
                QuickPocketView(stored: $quickPocketStored,
                                available: availableQuickTools(clip: clip, asset: asset),
                                isPhoto: asset.kind == .image,
                                awaitingSeek: desk.seekPending,
                                invoke: { quickTool($0, clip: clip, asset: asset) },
                                allTools: {
                                    if toolsFloating { dockFloatingTools() }
                                    else { toolsDockedBesideTimeline = false; landscapeInspectorTab = "tools" }
                                },
                                importControl: { workspaceImportButton(identifier: "workspace.add.quickPocket") })
            }
        }
    }

    private func availableQuickTools(clip: Clip, asset: MediaAsset) -> Set<QuickTool> {
        var result: Set<QuickTool> = [.trimDuration, .duplicate, .split]
        if asset.kind != .audio {
            result.formUnion([.smartCrop, .framing])
            if !clip.reversed { result.formUnion([.colorGrade, .photoStudio, .privacyMask]) }
            if !clip.reversed && clip.chromaKey == nil && clip.subjectMatte==nil { result.insert(.videoEffects) }
        }
        if !clip.reversed && asset.kind != .image { result.formUnion([.audioMix, .beats]) }
        if desk.beatGuide != nil { result.insert(.beats) }
        if !clip.reversed && asset.kind == .video { result.formUnion([.highlights, .gameEvents,.subjectCutout]) }
        return result
    }

    private func quickTool(_ item: QuickTool, clip: Clip, asset: MediaAsset) {
        guard desk.selection == clip, desk.asset(clip) == asset, desk.busy == nil,
              availableQuickTools(clip: clip, asset: asset).contains(item) else { return }
        switch item {
        case .trimDuration:
            desk.pausePreview()
            if asset.kind == .image { openInlineDuration(clip) }
            else { trimming = clip }
        case .split:
            guard !desk.seekPending else { return }
            Task { await desk.split() }
        case .duplicate: Task { await desk.duplicate() }
        case .smartCrop: startSmartCrop()
        case .framing:
            openFraming(clip,asset:asset)
        case .colorGrade:
            desk.pausePreview(); colorGradeRequest = ColorGradeRequest(clip: clip, asset: asset)
        case .videoEffects:
            desk.pausePreview(); timedEffectRequest = ColorGradeRequest(clip: clip, asset: asset)
        case .photoStudio:
            if asset.kind == .image || !desk.seekPending { studio = desk.studioRequest(for: clip) }
        case .audioMix:
            desk.pausePreview()
            inlineDurationPhoto = nil
            inlineVelocity = nil
            inlineAudioMix = AudioMixRequest(clip: clip, asset: asset)
            landscapeInspectorTab = "timeline"
            floatingTools = false; toolsDockedBesideTimeline = false
        case .beats: showBeatWorkshop = true
        case .highlights: startAnalysis(.highlights)
        case .gameEvents: startAnalysis(.gameEvents)
        case .subjectCutout:
            desk.pausePreview();subjectRequest=VideoSubjectRequest(clip:clip,asset:asset)
        case .privacyMask:
            desk.pausePreview(); privacyMaskRequest = PrivacyMaskRequest(clip: clip, asset: asset)
        }
    }

    private func openInlineDuration(_ clip: Clip) {
        inlineVelocity = nil
        inlineAudioMix = nil
        inlineDurationPhoto = clip
        landscapeInspectorTab = "timeline"
        floatingTools = false; toolsDockedBesideTimeline = false
    }

    private func velocityPlan(for clip: Clip) -> VelocityPlan? {
        clip.velocityPlan ?? VelocityPlan.constant(sourceTicks: clip.sourceDurationTicks, speed: clip.playbackSpeed)
    }

    private func openVelocity(_ clip: Clip, inline: Bool) {
        guard desk.selection == clip, velocityPlan(for: clip) != nil else { return }
        desk.pausePreview()
        if inline {
            inlineDurationPhoto = nil; inlineAudioMix = nil
            inlineVelocity = clip
            landscapeInspectorTab = "timeline"; floatingTools = false; toolsDockedBesideTimeline = false
        } else { sheetVelocity = clip }
    }

    private func inlineDurationCard(_ clip: Clip) -> some View {
        InlinePhotoDuration(clip: clip, cancel: { inlineDurationPhoto = nil }, apply: { duration in
            inlineDurationPhoto = nil
            let epoch = desk.workspaceEpoch
            Task {
                guard desk.workspaceEpoch == epoch else { return }
                await desk.photoDuration(clip, duration: duration)
            }
        }).id(clip.id)
    }

    private func landscapeTab(_ title: LocalizedStringKey, icon: String, value: String, forceActive: Bool = false) -> some View {
        let active = forceActive || effectiveLandscapeTab == value
        return Button {
            toolsDockedBesideTimeline = false
            landscapeInspectorTab = value
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(active ? palette.mint : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(active ? palette.mint.opacity(0.13) : palette.panel,
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(active ? .isSelected : [])
            .accessibilityIdentifier("workspace.tab." + value)
            .disabled(value == "tools" && desk.selection == nil)
    }

    private var header: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 6) {
                    brand
                    HStack(spacing: 4) { historyButtons; workspaceImportButton; workspaceTaskButton; Spacer(minLength: 3); exportAction }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        brand.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        historyButtons
                        workspaceImportButton
                        workspaceTaskButton
                        exportAction
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        brand
                        HStack(spacing: 4) { historyButtons; workspaceImportButton; workspaceTaskButton; Spacer(minLength: 3); exportAction }
                    }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(palette.ground)
    }

    // A view-only projection of existing task owners; the regular task tray
    // remains available even when the optional floating widget is hidden.
    // Activities are derived from the live window. Only operation identities,
    // never rendered results or player instances, are held by confirmations.
    @MainActor private var activityItems: [ActivityDockItem] {
        let epoch = desk.workspaceEpoch
        func current() -> Bool {
            desk.workspaceEpoch == epoch && desk.busy == nil && scenePhase == .active && !showWorkspaceTasks && !showFullscreenPreview
        }
        func projectReady() -> Bool {
            current() && desk.isProjectOpen
        }

        var result = ActivityDockItem.jobs(
            exports: backgroundMovie, crops: fastCrop,
            openExports: {
                guard current(), !showFastCrop else { return }
                showBackgroundMovies = true
            },
            openCrops: {
                guard current(), !showBackgroundMovies else { return }
                showFastCrop = true
            }
        )

        if desk.isProjectOpen, let progress = desk.scanStatus, let id = desk.activityScanID {
            result.append(.init(
                slot: .scan, token: id.uuidString, phase: .working,
                title: NSLocalizedString(progress.title, comment: ""),
                completed: progress.completed, total: progress.total,
                primary: .init(actText("Cancel scan"), "xmark.circle", confirm: true) {
                    guard projectReady(), desk.activityScanID == id, desk.scanStatus != nil else { return }
                    desk.cancelScan()
                }
            ))
        }

        if desk.isProjectOpen, let batch = desk.pendingImport, batch.epoch == epoch, !batch.assets.isEmpty {
            let id = batch.id
            let ids = batch.assets.map(\.id)
            func stillPrepared() -> Bool {
                guard projectReady(), let pending = desk.pendingImport else { return false }
                return pending.id == id && pending.epoch == epoch && pending.assets.map(\.id) == ids
            }
            result.append(.init(
                slot: .prepared, token: id.uuidString, phase: .ready,
                title: actFormat("%lld prepared items", Int64(ids.count)),
                primary: .init(actText("Add to timeline"), "plus.circle") {
                    Task { @MainActor in
                        guard stillPrepared() else { return }
                        await desk.applyPreparedImport(expectedID: id)
                    }
                },
                secondary: .init(actText("Discard"), "trash", confirm: true) {
                    guard stillPrepared() else { return }
                    desk.discardPreparedImport()
                }
            ))
        }

        if desk.isProjectOpen, let request = desk.pendingHighlights {
            let id = request.id
            result.append(.init(
                slot: .moments, token: id.uuidString, phase: .ready,
                title: actText("Moments ready"), detail: request.asset.filename,
                primary: .init(actText("Review"), "sparkles") {
                    guard projectReady(), desk.pendingHighlights?.id == id else { return }
                    desk.reviewHighlights()
                }
            ))
        }

        if desk.isProjectOpen, let request = desk.pendingCaptions {
            let id = request.id
            result.append(.init(
                slot: .captions, token: id.uuidString, phase: .ready,
                title: actText("Captions ready"), detail: request.asset.filename,
                primary: .init(actText("Review"), "captions.bubble") {
                    guard projectReady(), desk.pendingCaptions?.id == id else { return }
                    desk.reviewCaptions()
                }
            ))
        }

        if desk.isProjectOpen, let crop = desk.pendingCrop, crop.source.epoch == epoch {
            let id = crop.activityID
            result.append(.init(
                slot: .border, token: id.uuidString, phase: .ready,
                title: actText("Border crop ready"), detail: crop.source.asset.filename,
                primary: .init(actText("Review"), "crop") {
                    guard projectReady(), desk.pendingCrop?.activityID == id else { return }
                    openCropReview()
                },
                secondary: .init(actText("Discard"), "trash", confirm: true) {
                    guard projectReady(), desk.pendingCrop?.activityID == id else { return }
                    desk.clearCropReview()
                }
            ))
        }

        if desk.isProjectOpen, let message = desk.scanNotice {
            result.append(.init(
                slot: .scanNotice, token: message, phase: .warning,
                title: actText("Scan update"), detail: NSLocalizedString(message, comment: ""),
                primary: .init(actText("Dismiss"), "xmark") {
                    guard projectReady(), desk.scanNotice == message else { return }
                    desk.clearScanNotice()
                }
            ))
        }

        if let message = desk.note {
            result.append(.init(
                slot: .notice, token: message, phase: .info,
                title: actText("Workspace update"), detail: NSLocalizedString(message, comment: ""),
                primary: .init(actText("Dismiss"), "xmark") {
                    guard current(), desk.note == message else { return }
                    desk.note = nil
                }
            ))
        }
        return result
    }

    private var scanResultCount: Int {
        (desk.pendingHighlights == nil ? 0 : 1) + (desk.pendingCaptions == nil ? 0 : 1) +
        (desk.scanNotice == nil ? 0 : 1) + (desk.pendingCrop == nil ? 0 : 1) +
        (desk.pendingImport == nil ? 0 : 1)
    }

    private var movieUpdates: Bool {
        backgroundMovie.running || !backgroundMovie.receipts.isEmpty || backgroundMovie.issue != nil ||
            backgroundMovie.jobs.contains(where: { $0.status.queued })
    }
    private var cropUpdates: Bool {
        // Keep a finished no-border batch or interrupted work discoverable.
        fastCrop.batch != nil || fastCrop.running || fastCrop.saving || fastCrop.issue != nil
    }
    private var cropQueueLabel: String? {
        if let batch = fastCrop.batch {
            return String(localized:"Crop queue · \(batch.scannedCount)/\(batch.items.count) checked")
        }
        if fastCrop.running { return String(localized:"Preparing crop queue") }
        if fastCrop.issue != nil { return String(localized:"Crop queue · Review issue") }
        return nil
    }
    private var taskCount: Int {
        scanResultCount + (desk.scanStatus == nil ? 0 : 1) + (desk.note == nil ? 0 : 1) +
        (desk.beatNotice == nil ? 0 : 1) + (movieUpdates ? 1 : 0) + (cropUpdates ? 1 : 0)
    }
    private var taskRunning: Bool {
        desk.scanStatus != nil || backgroundMovie.activityStatus.isWorking || fastCrop.running || fastCrop.saving
    }

    private var workspaceImportButton: some View { workspaceImportButton(identifier: "workspace.add.persistent") }

    private func workspaceImportButton(identifier: String) -> some View {
        Menu { importOptions } label: {
            Image(systemName: "plus.circle.fill").font(.title3.weight(.semibold))
                .foregroundStyle(palette.mint)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Add media from Photos, Files or Photo studio")
            .accessibilityIdentifier(identifier)
    }

    /// The badge is always the same size, even if a scan finishes, a
    /// queue grows, or a notice appears. Reviews and cancellation stay
    /// available without shrinking the preview or timeline.
    private var workspaceTaskButton: some View {
        Button { showWorkspaceTasks = true } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "tray").font(.title3.weight(.medium))
                    .foregroundStyle(taskCount == 0 ? .secondary : palette.mint)
                    .frame(width: 44, height: 44)
                if taskRunning {
                    ProgressView().controlSize(.mini)
                        .padding(3).background(palette.ground, in: Circle())
                } else if backgroundMovie.activityStatus.heldPause {
                    Image(systemName: "pause.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(palette.ground)
                        .padding(.horizontal, 4).frame(height: 15)
                        .background(palette.lavender, in: Capsule())
                } else if taskCount > 0 {
                    Text(taskCount > 9 ? "9+" : String(taskCount))
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(palette.ground)
                        .padding(.horizontal, 4).frame(height: 15)
                        .background(palette.mint, in: Capsule())
                }
            }.frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Workspace tasks")
            .accessibilityValue(backgroundMovie.activityStatus.heldPause
                                ? Text(verbatim: actFormat("Export queue paused · %lld waiting", Int64(backgroundMovie.activityStatus.waiting)))
                                : Text("\(taskCount) task updates"))
            .accessibilityIdentifier("workspace.tasks")
    }

    private func closeTasks(then action: @escaping () -> Void) {
        afterTaskPanel = action
        showWorkspaceTasks = false
    }

    private var taskPanel: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // A single full-width activation target, including the
                    // indicator. No adjacent or nested switch recognizer can
                    // intercept the tap during sheet presentation.
                    Button { showActivityDock.toggle() } label: {
                        HStack(spacing: 8) {
                            Label(actText("Floating task widget"), systemImage: "pip")
                            Spacer(minLength: 8)
                            Capsule()
                                .fill(showActivityDock ? palette.mint : Color.secondary.opacity(0.45))
                                .overlay(alignment: showActivityDock ? .trailing : .leading) {
                                    Circle().fill(Color.white).frame(width: 26, height: 26)
                                        .padding(3)
                                }
                                .frame(width: 52, height: 32)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(actText("Floating task widget"))
                    .accessibilityValue(actText(showActivityDock ? "On" : "Off"))
                    .accessibilityIdentifier("workspace.activity.toggle")
                    if let progress = desk.scanStatus {
                        EditorTaskBar(title: progress.title, completed: progress.completed, total: progress.total,
                                      cancel: desk.cancelScan)
                    }
                    if let batch = desk.pendingImport {
                        HStack {
                            Button("Add to timeline · \(batch.assets.count)", systemImage: "plus.circle") {
                                closeTasks { Task { await desk.applyPreparedImport(expectedID: batch.id) } }
                            }.disabled(desk.busy != nil)
                            Spacer(minLength: 4)
                            Button("Discard import", systemImage: "xmark", action: desk.discardPreparedImport)
                                .disabled(desk.busy != nil)
                        }
                    }
                    if let request = desk.pendingHighlights {
                        Button("Review moments · " + request.asset.filename, systemImage: "sparkles") {
                            closeTasks { desk.reviewHighlights() }
                        }
                    }
                    if let request = desk.pendingCaptions {
                        Button("Review captions · " + request.asset.filename, systemImage: "text.bubble") {
                            closeTasks { desk.reviewCaptions() }
                        }
                    }
                    if let crop = desk.pendingCrop {
                        HStack {
                            Button("Review border crop · " + crop.source.asset.filename, systemImage: "crop") {
                                closeTasks { openCropReview() }
                            }
                            Spacer(minLength: 4)
                            Button("Dismiss", systemImage: "xmark", action: desk.clearCropReview)
                        }
                    }
                    if let message = desk.scanNotice {
                        EditorNoticeBanner(message: message, dismiss: desk.clearScanNotice)
                    }
                    if let note = desk.note {
                        EditorNoticeBanner(message: note, dismiss: { desk.note = nil })
                    }
                    if let beatNotice = desk.beatNotice {
                        Text(beatNotice).font(.caption).foregroundStyle(.secondary)
                    }
                    if movieUpdates {
                        Button {
                            closeTasks { showBackgroundMovies = true }
                        } label: {
                            let status = backgroundMovie.activityStatus
                            VStack(alignment: .leading, spacing: 4) {
                                if status.heldPause {
                                    Label(actFormat("Export queue paused · %lld waiting", Int64(status.waiting)), systemImage: "pause.circle")
                                    Text(actText("Resume or stop the queue to unlock media tasks."))
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Label(backgroundMovie.running ? "Rendering in background" :
                                          backgroundMovie.issue != nil ? "Export notice" :
                                          status.waiting > 0 ? actFormat("Exports waiting · %lld", Int64(status.waiting)) :
                                          "\(backgroundMovie.receipts.count) exports ready", systemImage: "film")
                                }
                            }
                        }
                    }
                    if cropUpdates {
                        Button {
                            closeTasks { showFastCrop = true }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(fastCrop.saving ? "Saving crop copies" : "Fast crop", systemImage: "crop")
                                if let batch = fastCrop.batch {
                                    if fastCrop.running {
                                        ProgressView(value: Double(batch.resolvedCount), total: Double(batch.items.count)) {
                                            Text("\(batch.resolvedCount) / \(batch.items.count) resolved").font(.caption2.monospacedDigit())
                                        }
                                    }
                                    Text("\(batch.scannedCount) / \(batch.items.count) checked").font(.caption.monospacedDigit())
                                    if batch.noBorderCount>0 { Text("\(batch.noBorderCount) photos need no border crop").font(.caption2).foregroundStyle(.secondary) }
                                    if batch.failedCount>0 { Text("\(batch.failedCount) not verified").font(.caption2).foregroundStyle(.secondary) }
                                } else if fastCrop.running { ProgressView("Preparing crop queue") }
                                else if let issue = fastCrop.issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    if taskCount == 0 {
                        Text("No pending tasks").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.bordered)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Workspace tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showWorkspaceTasks = false } } }
        }
        .presentationDetents([.height(280), .medium])
        .presentationDragIndicator(.visible)
    }

    private var brand: some View {
        HStack(spacing: 8) {
            Button { openProjects() } label: {
                Label("Projects", systemImage: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 44)
            }.buttonStyle(.plain).accessibilityLabel("Back to Projects")
            VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("Angel").font(.title3.monospaced().weight(.heavy))
                    .tracking(-0.9).foregroundStyle(palette.mint)
                Text("Touch").font(.title3.weight(.bold)).tracking(-0.5)
            }.accessibilityElement(children: .combine)
            }
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.headline)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Settings")
        }
    }

    private var startHome: some View {
        StudioStart(photos: { importFromHome(photos: true) }, files: { importFromHome(photos: false) },
                    studio: openPhotoStudioFromHome, projects: openProjects,
                    settings: { showSettings = true }, fastCrop: { showFastCrop = true }, cropQueueLabel: cropQueueLabel, taskControl: { workspaceTaskButton })
            .disabled(desk.busy != nil)
            .safeAreaInset(edge:.bottom) {
                if desk.isProjectOpen && desk.project.clips.isEmpty {
                    firstImportStatus
                }
            }
    }

    @ViewBuilder private var firstImportStatus: some View {
        if desk.scanStatus != nil || desk.pendingImport != nil || desk.scanNotice != nil {
            VStack(alignment:.leading,spacing:8) {
                if let progress = desk.scanStatus {
                    EditorTaskBar(title:progress.title,completed:progress.completed,total:progress.total,cancel:desk.cancelScan)
                }
                if let batch = desk.pendingImport {
                    HStack {
                        Button("Add to timeline · \(batch.assets.count)",systemImage:"plus.circle") {
                            Task { await desk.applyPreparedImport(expectedID:batch.id) }
                        }.buttonStyle(.borderedProminent).disabled(desk.busy != nil)
                            .accessibilityIdentifier("home.import.commit")
                        Spacer(minLength:4)
                        Button("Discard import",systemImage:"xmark",action:desk.discardPreparedImport)
                            .buttonStyle(.bordered).disabled(desk.busy != nil)
                    }
                }
                if let notice = desk.scanNotice {
                    HStack {
                        Text(notice).font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength:4)
                        Button("Dismiss", action: desk.clearScanNotice).frame(minHeight:44)
                    }
                }
            }.padding(12).frame(maxWidth:.infinity,alignment:.leading)
                .background(palette.ground)
                .accessibilityIdentifier("home.import.status")
        }
    }

    private func openPhotoStudioFromHome() { openPhotoStudio(StudioRequest()) }

    private func openPhotoStudio(_ request: StudioRequest) {
        if desk.isProjectOpen {
            studio = request
        } else {
            Task {
                // Home, the library and Fast Crop get the same explicit save
                // destination. Entering the studio alone never creates a draft.
                await desk.newProject(persistEmpty: false)
                guard desk.isProjectOpen else { return }
                showHomeWhenClosed = false
                studio = request
            }
        }
    }

    private func returnHomeFromProjects() {
        guard !desk.isProjectOpen, desk.busy == nil else { return }
        showHomeWhenClosed = true
    }

#if DEBUG
    @MainActor
    private func debugProjectNavigation() async throws -> String {
        // Only called by the fresh CI Simulator using its generated sample project.
        guard !desk.isProjectOpen, let legacy = desk.drafts.first(where: { $0.id == WorkspaceProjects.legacyID })
        else { throw CocoaError(.fileReadCorruptFile) }
        let document = try WorkspaceProjects.url(for: legacy.id)
        let bytes = try Data(contentsOf: document)
        let original = try WorkspaceProjects.read(legacy.id)
        let baseline = Set(desk.drafts.map(\.id))
        returnHomeFromProjects()
        guard showHomeWhenClosed else { throw CocoaError(.fileReadCorruptFile) }
        await desk.newProject(persistEmpty: false)
        guard desk.isProjectOpen, desk.project.clips.isEmpty,
              Set(try WorkspaceProjects.list().map(\.id)) == baseline else {
            throw CocoaError(.fileReadCorruptFile)
        }
        openProjects()
        guard !desk.isProjectOpen, Set(desk.drafts.map(\.id)) == baseline else {
            throw CocoaError(.fileReadCorruptFile)
        }
        await desk.openProject(legacy.id)
        guard desk.isProjectOpen, desk.project == original else { throw CocoaError(.fileReadCorruptFile) }
        openProjects()
        await desk.newProject()
        guard desk.isProjectOpen else { throw CocoaError(.fileReadCorruptFile) }
        openProjects()
        let created = Set(desk.drafts.map(\.id)).subtracting(baseline)
        guard created.count == 1, let id = created.first else { throw CocoaError(.fileReadCorruptFile) }
        let createdDocument = try WorkspaceProjects.url(for: id)
        await desk.deleteProject(id)
        guard !desk.isProjectOpen, Set(desk.drafts.map(\.id)) == baseline,
              !FileManager.default.fileExists(atPath: createdDocument.path),
              try Data(contentsOf: document) == bytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return "Native workspace route: Home, ephemeral import cancellation, reopen legacy, explicit draft create/delete; original saved bytes unchanged."
    }
#endif

    private func importFromHome(photos: Bool) {
        if desk.isProjectOpen {
            if photos { openPhotos(fromHome: true) } else { openFiles(fromHome: true) }
        } else {
            Task {
                await desk.newProject(persistEmpty: false)
                guard desk.isProjectOpen else { return }
                showHomeWhenClosed = false
                if photos { openPhotos(fromHome: true) } else { openFiles(fromHome: true) }
            }
        }
    }

    private func openProjects() {
        showHomeWhenClosed = false
        if desk.isProjectOpen { desk.closeProject() }
        else { desk.refreshDrafts() }
    }

    private var projectsHome: some View {
        ProjectLibrary(drafts: desk.drafts, busy: desk.busy,
                       interruptedProjectID: desk.interruptedProjectID,
                       newProject: { Task { await desk.newProject() } },
                       home: returnHomeFromProjects,
                       settings: { showSettings = true },
                       delete: { id in Task { await desk.deleteProject(id) } },
                       open: { id in Task { await desk.openProject(id) } },
                       studio: openPhotoStudioFromHome,
                       refresh: { desk.refreshDrafts() },
                       backup: { draft in Task { await desk.requestBackupCheck(draft) } },
                       restoreBackup: { url in Task { await desk.restoreBackup(url) } },
                       backupReceipt: desk.backupReceipt,
                       cancelOperation: { desk.cancelOperation() },
                       reportIssue: { desk.note = $0 }, taskControl: { workspaceTaskButton })
    }

    private func historyContext(_ impact: ProjectDocumentHistory.Impact?) -> String? {
        switch impact {
        case let .sequence(id, title) where id != desk.activeSequenceID: title
        case .sequences: String(localized: "Several sequences")
        case .mediaCatalog: String(localized: "Project media")
        default: nil
        }
    }

    private func historyButton(forwards: Bool) -> some View {
        let context = historyContext(forwards ? desk.redoImpact : desk.undoImpact)
        let label = context.map {
            forwards ? String(localized: "Redo in \($0)") : String(localized: "Undo in \($0)")
        } ?? (forwards ? String(localized: "Redo edit") : String(localized: "Undo edit"))
        return Button { Task { await desk.undo(forwards) } } label: {
            VStack(spacing: 2) {
                Image(systemName: forwards ? "arrow.uturn.forward" : "arrow.uturn.backward")
                if let context {
                    Text(context).font(.system(size: 8, weight: .semibold)).lineLimit(1)
                        .foregroundStyle(palette.mint)
                        .frame(maxWidth: 40)
                }
            }.frame(width: 44, height: 44).contentShape(Rectangle())
        }.disabled(forwards ? !desk.canRedo : !desk.canUndo)
            .buttonStyle(.plain)
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier(forwards ? "workspace.redo" : "workspace.undo")
    }

    private var undoButton: some View { historyButton(forwards: false) }
    private var redoButton: some View { historyButton(forwards: true) }

    private var historyButtons: some View {
        HStack(spacing: 0) { undoButton; redoButton }
            .font(.subheadline.weight(.semibold))
            .modifier(EditorGlass(radius: 11))
    }

    @ViewBuilder private var exportCommands: some View {
        if !desk.movieExports.isEmpty || !desk.quickExports.isEmpty {
            Section("Ready to share") {
                ForEach(desk.movieExports.reversed()) { movie in
                    ShareLink(item: movie.url) { Label("Share " + movie.name, systemImage: "square.and.arrow.up") }
                }
                ForEach(desk.quickExports.reversed()) { output in
                    ShareLink(item: output.url) { Label(output.kind.name + " · " + output.detail, systemImage: output.kind.icon) }
                }
            }
        }
        Section("Video") {
            Button { Task { await desk.exportMovie() } } label: { Label("Clean MP4", systemImage: "film") }
            if !desk.captionTimeline.isEmpty {
                Button { Task { await desk.exportMovie(captionStyle: captionStyle) } } label: {
                    Label("With captions · " + captionStyle.rawValue.capitalized, systemImage: "captions.bubble")
                }
            }
        }
        Section("Background export · up to 1080p") {
            Button("Clean MP4 in background",systemImage:"film") { startBackgroundMovie(style:nil) }
                .disabled(backgroundMovie.running || fastCrop.running || fastCrop.saving)
            if !desk.captionTimeline.isEmpty {
                Button("Captioned MP4 in background",systemImage:"captions.bubble") { startBackgroundMovie(style:captionStyle) }
                    .disabled(backgroundMovie.running || fastCrop.running || fastCrop.saving)
            }
            Button("Background exports",systemImage:"tray.full") { showBackgroundMovies=true }
        }
        Section("Quick outputs") {
            Button { Task { await desk.exportQuick(.audio) } } label: { Label("Timeline audio · M4A", systemImage: "waveform") }
                .disabled(!desk.project.clips.contains { desk.asset($0)?.kind != .image })
            Button { Task { await desk.exportQuick(.frame) } } label: { Label("Clean frame · PNG (up to 1920 px)", systemImage: "photo") }
                .disabled(desk.seekPending || !desk.project.clips.contains { desk.asset($0)?.kind != .audio })
        }
    }

    private func startBackgroundMovie(style:CaptionBurnStyle?) {
        guard !backgroundMovie.running,!fastCrop.running,!fastCrop.saving else {
            desk.note="Finish the current media job before starting another.";return
        }
        do {
            try desk.startBackgroundMovie(backgroundMovie, crops: fastCrop, style: style)
        } catch { desk.note=error.localizedDescription }
    }

    private var exportAction: some View {
        Menu {
            exportCommands
        } label: {
            exportLabel("Export", menu: true)
        }.buttonStyle(.plain)
            .disabled(count == 0).opacity(count == 0 ? 0.45 : 1)
            .accessibilityLabel("Export video, timeline audio or clean frame")
            .accessibilityValue(Text(readyExportLabel ?? ""))
    }

    private var readyExportLabel: String? {
        let ready = desk.movieExports.count + desk.quickExports.count
        return ready > 0 ? "\(ready) ready" : nil
    }

    private func exportLabel(_ title: String, detail: String? = nil, menu: Bool = false) -> some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: 1) {
                Text(LocalizedStringKey(title)).font(.subheadline.weight(.bold)).fixedSize()
                if let detail { Text(LocalizedStringKey(detail)).font(.caption2.weight(.semibold)).fixedSize() }
            }
            Image(systemName: menu ? "chevron.down" : (title == "Share" ? "square.and.arrow.up" : "arrow.up.right"))
                .font(.caption.weight(.bold))
        }.foregroundStyle(palette.ground)
            .padding(.horizontal, 11).frame(minHeight: 44)
            .background(palette.mint, in: RoundedRectangle(cornerRadius: 11))
            .contentShape(RoundedRectangle(cornerRadius: 11))
    }

    private var previewAspect: CGSize {
        CGSize(width: CGFloat(desk.project.canvasWidth), height: CGFloat(desk.project.canvasHeight))
    }

    private func previewWorkspace(height: CGFloat, compactTransport: Bool, canResizePreview: Bool = false,
                                  showControls: Bool = true, showCaptionControls: Bool = true) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if showControls {
            HStack {
                Menu {
                    importOptions
                } label: {
                    Label("Add", systemImage: "plus").font(.subheadline.bold()).lineLimit(1)
                        .padding(.horizontal, 11).frame(minHeight: 44)
                        .foregroundStyle(palette.mint)
                        .background(palette.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain).accessibilityLabel("Add media from Photos, Files or Photo studio")
                Button {
                    desk.pausePreview()
                    studio = StudioRequest()
                } label: {
                    Image(systemName: "camera.filters").foregroundStyle(palette.lavender)
                        .frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Open photo studio")
                Spacer(minLength: 4)
                if canResizePreview {
                    Button {
                        if reduceMotion { largePortraitPreview.toggle() }
                        else { withAnimation(.easeInOut(duration: 0.18)) { largePortraitPreview.toggle() } }
                    } label: {
                        Image(systemName: largePortraitPreview ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 44, height: 44)
                            .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
                    }.buttonStyle(.plain)
                        .accessibilityLabel(largePortraitPreview ? "Compact preview" : "Enlarge preview")
                }
                canvasMenu
            }
            }
            ZStack {
                Color.black
                if count > 0 {
                    if !showFullscreenPreview {
                        ZoomableEditorPlayer(player: desk.player, aspect: previewAspect,
                                             captions: showCaptions ? desk.captionTimeline : nil,
                                             style: captionStyle, viewport: $previewZoom)
                    }
                } else {
                    emptyPreview
                }
            }.frame(height: height)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.hairline).allowsHitTesting(false) }
                .overlay(alignment: .topTrailing) {
                    if let note = desk.note, desk.busy == nil, count > 0, !showActivityDock {
                        Button {
                            showWorkspaceTasks = true
                        } label: {
                            HStack(spacing: 6) {
                                PixelAngelMark(palette: palette).frame(width: 24, height: 22)
                                Text(LocalizedStringKey(note)).font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                Image(systemName: "chevron.right").font(.caption2)
                            }.padding(.horizontal, 9).frame(minHeight: 44)
                                .frame(maxWidth: 180)
                                .modifier(EditorGlass(radius: 18))
                        }.buttonStyle(.plain).padding(5)
                            .accessibilityLabel(Text(LocalizedStringKey(note)))
                            .accessibilityHint("Open workspace tasks")
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if count > 0 {
                        Button { showFullscreenPreview = true } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.bold)).foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 11))
                        }.buttonStyle(.plain).padding(5)
                            .accessibilityLabel("Open full-screen preview")
                            .accessibilityIdentifier("preview.fullscreen")
#if DEBUG
                            .accessibilityValue(Text(
                                ProcessInfo.processInfo.arguments.contains("--angel-gesture-ui-test") &&
                                desk.project.clips.contains(where: {
                                    $0.id.uuidString == "80000000-0000-0000-0000-000000000001"
                                }) ? "gesture-fixture" : desk.pickerTestIdentity
                            ))
#endif

                    }
                }

            if count > 0 {
                EditorTransport(player: desk.player, durationTicks: desk.length,
                                seekPending: desk.seekPending, compact: compactTransport,
                                playbackFailed: desk.previewFailed, recoveringPreview: desk.recoveringPreview,
                                seek: { seekTimeline($0) }, retryPreview: {Task{await desk.retryPreview()}}, cancelRecovery: desk.cancelCompatiblePreview,
                                play: desk.playPreview, pause: desk.pausePreview, pendingPlay: desk.previewPlayIntent != nil)
            }
            if showCaptionControls && !desk.captionTimeline.isEmpty { captionControls }
        }
        .padding(9)
        .background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.hairline) }
    }

    private var canvasMenu: some View {
        Menu {
            Button("Original · selected photo/video") { Task { await desk.matchSourceCanvas() } }
                .disabled(desk.selection == nil || desk.selection.flatMap { desk.asset($0) }?.kind == .audio)
            Menu("Landscape 16:9") {
                ForEach([720, 1080, 1440, 2160, 4320], id: \.self) { short in
                    if let size = CanvasResolution.standard(shortSide: short, portrait: false) {
                        Button("\(size.width) × \(size.height)") {
                            Task { await desk.setCanvas(width: size.width, height: size.height) }
                        }
                    }
                }
            }
            Menu("Portrait 9:16") {
                ForEach([720, 1080, 1440, 2160, 4320], id: \.self) { short in
                    if let size = CanvasResolution.standard(shortSide: short, portrait: true) {
                        Button("\(size.width) × \(size.height)") {
                            Task { await desk.setCanvas(width: size.width, height: size.height) }
                        }
                    }
                }
            }
            Button("Square · 1080 × 1080") { Task { await desk.setCanvas(width: 1080, height: 1080) } }
            Button("Square · 2160 × 2160") { Task { await desk.setCanvas(width: 2160, height: 2160) } }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "viewfinder").font(.caption)
                Text("\(desk.project.canvasWidth) × \(desk.project.canvasHeight)")
                    .font(.caption.monospacedDigit().weight(.medium))
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }.padding(.horizontal, 9).frame(minHeight: 44)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityLabel("Canvas size")
            .accessibilityValue(Text("\(desk.project.canvasWidth) × \(desk.project.canvasHeight)"))
            .accessibilityIdentifier("workspace.canvas.size")
    }

    private var emptyPreview: some View {
        ZStack {
            LinearGradient(colors: [palette.raised, palette.ground],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            ViewThatFits(in: .vertical) {
                VStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16).strokeBorder(palette.mint.opacity(0.45))
                            .frame(width: 48, height: 48)
                        Image(systemName: "film").font(.system(size: 22, weight: .light))
                            .foregroundStyle(palette.mint)
                    }.accessibilityHidden(true)
                    Text(LocalizedStringKey(desk.pendingImport == nil ? "Your next cut" : "Your media is ready")).font(.title2.weight(.bold))
                    Text(LocalizedStringKey(desk.pendingImport == nil ? "Start with a video, photo or audio file." : "Open your selected media on the timeline."))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    emptyImportAction
                }.padding(9)
                VStack(spacing: 8) {
                    Text(LocalizedStringKey(desk.pendingImport == nil ? "Your next cut" : "Your media is ready")).font(.headline.weight(.bold))
                    emptyImportAction
                }.padding(8)
            }
        }
    }

    private func openFiles(fromHome: Bool = false) {
        guard desk.canPrepareImport else {
            desk.note = "Finish or dismiss the current import or source scan first."
            return
        }
        pickerEpoch = desk.workspaceEpoch
        firstImportIntent = fromHome ? desk.firstImportIntent() : nil
        pickingFiles = true
    }

    private func consumePhotosAfterDismissal() {
        guard !pickingPhotos, !photosItems.isEmpty else { return }
        let items = photosItems
        let epoch = pickerEpoch
        let intent = firstImportIntent
        pickerEpoch = nil; firstImportIntent = nil
        photosItems = []
        guard let epoch, desk.workspaceEpoch == epoch, desk.isProjectOpen else { return }
        Task { @MainActor in
            // Let the dismissed controller's presentation transaction finish
            // before starting provider reads or changing the workspace.
            await Task.yield()
            guard desk.workspaceEpoch == epoch, desk.isProjectOpen else { return }
            await desk.preparePhotos(items, firstImport: intent)
        }
    }

    private func openPhotos(fromHome: Bool = false) {
        guard desk.canPrepareImport else {
            desk.note = "Finish or dismiss the current import or source scan first."
            return
        }
        guard !pickingPhotos else { return }
        photosItems = []
        pickerEpoch = desk.workspaceEpoch
        firstImportIntent = fromHome ? desk.firstImportIntent() : nil
        pickingPhotos = true
    }

    @ViewBuilder private var importOptions: some View {
        Button("Photos & video", systemImage: "photo.on.rectangle") { openPhotos() }
        Button("Files", systemImage: "folder") { openFiles() }
        if !desk.project.assets.isEmpty {
            Button("Project media", systemImage: "film.stack") { mediaQuery = ""; showProjectMedia = true }
        }
        Button("Photo studio", systemImage: "camera.filters") {
            desk.pausePreview()
            studio = StudioRequest()
        }
    }

    @ViewBuilder private var emptyImportAction: some View {
        if let batch = desk.pendingImport {
            Button {
                Task { await desk.applyPreparedImport(expectedID: batch.id) }
            } label: {
                Label(LocalizedStringKey(batch.assets.count == 1 && batch.assets.first?.kind == .video ? "Open video" : "Add to timeline"),
                      systemImage: "play.rectangle")
                    .font(.subheadline.weight(.bold)).frame(minHeight: 44)
                    .padding(.horizontal, 18)
                    .foregroundStyle(palette.ground)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 11))
            }.buttonStyle(.plain)
                .disabled(desk.busy != nil)
                .accessibilityIdentifier("import.openPrepared")
        } else if desk.scanStatus != nil || desk.busy != nil {
            Label("Opening media…", systemImage: "film")
                .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
        } else {
            Menu {
                importOptions
            } label: {
                Label("Import media", systemImage: "plus")
                    .font(.subheadline.weight(.bold)).frame(minHeight: 44)
                    .padding(.horizontal, 18)
                    .foregroundStyle(palette.ground)
                    .background(palette.mint, in: RoundedRectangle(cornerRadius: 11))
            }.buttonStyle(.plain)
        }
    }

    private var captionStyleMenu: some View {
        Menu {
            ForEach(CaptionBurnStyle.allCases, id: \.self) { style in
                Button {
                    captionStyle = style
                } label: {
                    Label(style.rawValue.capitalized,
                          systemImage: captionStyle == style ? "checkmark.circle.fill" : "circle")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "textformat")
                Text(captionStyle.rawValue.capitalized)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }.font(.caption.weight(.semibold))
                .frame(minHeight: 44)
                .padding(.horizontal, 9)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain)
            .accessibilityLabel("Caption style")
            .accessibilityValue(captionStyle.rawValue.capitalized)
    }

    private var captionControls: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Toggle("Preview captions", isOn: $showCaptions).font(.caption.weight(.medium))
                    Spacer(minLength: 4)
                    captionStyleMenu
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Preview captions", isOn: $showCaptions).font(.caption.weight(.medium))
                    captionStyleMenu
                }
            }
            HStack {
                Text("Choose captioned or clean MP4 from Export. SRT is a separate subtitle file.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                srtAction
            }
            if !desk.movieExports.isEmpty {
                let ready = desk.movieExports.map(\.name).joined(separator: "  ·  ")
                Text("Ready: \(ready)")
                    .font(.caption2.weight(.medium)).foregroundStyle(palette.mint)
            }
        }.padding(.horizontal, 7)
    }

    private var srtAction: some View {
        Group {
            if let url = desk.exportedSRT {
                ShareLink(item: url) {
                    Label("Share SRT", systemImage: "doc.text").font(.caption.weight(.semibold))
                        .frame(minHeight: 44)
                }
            } else {
                Button { Task { await desk.exportCaptions() } } label: {
                    Label("Export SRT", systemImage: "doc.text").font(.caption.weight(.semibold))
                        .frame(minHeight: 44)
                }
            }
        }.buttonStyle(.bordered)
    }

    private func seekTimeline(_ ticks: Int64) {
        desk.pausePreview()
        desk.seek(to: ticks)
    }

    private enum SequenceDialog: Identifiable {
        case create, rename(UUID), duplicate(UUID)
        var id: String {
            switch self { case .create: "create"; case .rename(let id): "rename-" + id.uuidString
            case .duplicate(let id): "duplicate-" + id.uuidString }
        }
        var title: LocalizedStringKey {
            switch self { case .create: "New sequence"; case .rename: "Rename sequence"; case .duplicate: "Duplicate sequence" }
        }
    }

    private func showSequenceDialog(_ dialog: SequenceDialog, title: String) {
        sequenceTitle = title; sequenceDialog = dialog
    }

    private var sequenceRail: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 5) {
                    ForEach(desk.sequences) { sequence in
                        Button {
                            Task { await desk.selectSequence(sequence.id) }
                        } label: {
                            Label(sequence.title, systemImage: sequence.id == desk.activeSequenceID ? "film.stack.fill" : "film.stack")
                                .font(.caption.weight(.semibold)).lineLimit(1)
                                .frame(minHeight: 44).padding(.horizontal, 10)
                                .foregroundStyle(sequence.id == desk.activeSequenceID ? palette.mint : Color.secondary)
                                .background(sequence.id == desk.activeSequenceID ? palette.mint.opacity(0.13) : palette.raised,
                                            in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(sequence.id == desk.activeSequenceID ? .isSelected : [])
                            .accessibilityIdentifier("sequence." + sequence.id.uuidString)
                    }
                }.disabled(!desk.canSwitchSequence)
            }
            if desk.beatGuide != nil {beatGuideAccess(iconOnly:true)}
            Button {
                showSequenceDialog(.create, title: "Sequence \(desk.sequences.count + 1)")
            } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("New sequence")
                .disabled(!desk.canSwitchSequence || desk.sequences.count >= ProjectDocument.maximumSequences)
            if let active = desk.sequences.first(where: { $0.id == desk.activeSequenceID }) {
                Menu {
                    Button("Rename sequence", systemImage: "pencil") { showSequenceDialog(.rename(active.id), title: active.title) }
                    Button("Duplicate sequence", systemImage: "plus.square.on.square") {
                        showSequenceDialog(.duplicate(active.id), title: active.title + " Copy")
                    }.disabled(desk.sequences.count >= ProjectDocument.maximumSequences)
                    Button(role: .destructive) { pendingSequenceRemoval = active } label: {
                        Label("Remove sequence", systemImage: "trash")
                    }.disabled(desk.sequences.count <= 1)
                } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                    .buttonStyle(.plain).accessibilityLabel("Sequence actions")
                    .disabled(!desk.canSwitchSequence)
            }
        }
    }

    private var timelineCard: some View { timelineCard(compact: false) }

    private func timelineCard(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 3 : 9) {
            if !compact {
                HStack(alignment: .firstTextBaseline) {
                    Text("Timeline").font(.headline.weight(.semibold))
                    Spacer(minLength: 4)
                    (Text("Clips · \(count)") + Text(" · " + timeLabel(Double(desk.length) / scale)))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if desk.sequences.count <= 1,desk.beatGuide != nil {beatGuideAccess(iconOnly:true)}
                    if desk.sequences.count <= 1 {
                        Menu {
                            Button("New sequence", systemImage: "plus") {
                                showSequenceDialog(.create, title: "Sequence 2")
                            }
                            if let first = desk.sequences.first {
                                Button("Rename sequence", systemImage: "pencil") { showSequenceDialog(.rename(first.id), title: first.title) }
                                Button("Duplicate sequence", systemImage: "plus.square.on.square") {
                                    showSequenceDialog(.duplicate(first.id), title: first.title + " Copy")
                                }
                            }
                        } label: { Image(systemName: "film.stack").frame(width: 44, height: 44) }
                            .buttonStyle(.plain).accessibilityLabel("Sequence actions")
                            .disabled(!desk.canSwitchSequence)
                    }
                }
            }
            if compact || desk.sequences.count > 1 { sequenceRail }
            if count > 0 {
                let timelineEpoch=desk.workspaceEpoch
                let timelineSequence=desk.activeSequenceID
                TimelineWorkspace(project: desk.project, selectedID: desk.selectedID,
                                  player: desk.player, seekPending: desk.seekPending,
                                  choose: { desk.choose($0) }, seek: { seekTimeline($0) }, compact: compact,
                                  editsLocked: desk.busy != nil || desk.backgroundRenderActive,
                                  trimEdge: { plan, tick in
                                      let epoch = desk.workspaceEpoch
                                      Task { await desk.applyDirectTrim(plan, tick: tick, epoch: epoch) }
                                  }, clipAction: { clip, action in
                                      let epoch = desk.workspaceEpoch
                                      guard desk.busy == nil, desk.project.clips.contains(clip) else { return }
                                      if case .trim = action {
                                          desk.choose(clip)
                                          if desk.asset(clip)?.kind == .image {
                                              if compact {openInlineDuration(clip)} else {durationPhoto=clip}
                                          } else {trimming=clip}
                                      } else {
                                          Task { await desk.applyTimelineAction(action, clip: clip, epoch: epoch) }
                                      }
                                  }, moveClip: { plan, placement in
                                      let epoch = desk.workspaceEpoch
                                      Task { await desk.applyDirectMove(plan, placement: placement, epoch: epoch) }
                                  },hostSession:Binding(get:{desk.timelineSession},set:{value in
                                      guard desk.workspaceEpoch==timelineEpoch,desk.activeSequenceID==timelineSequence else{return}
                                      desk.timelineSession=value
                                  }),applyBatch:{plan in
                                      guard let timelineSequence else{return}
                                      Task{await desk.applyCreatorBatch(plan,epoch:timelineEpoch,sequenceID:timelineSequence)}
                                  })
            } else {
                Text("Clips will appear here with their exact timing.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }

        }.padding(compact ? 4 : 11).background(palette.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.hairline) }
    }

    private func startAnalysis(_ profile: EditingProfile) {
        guard desk.scanStatus == nil else {
            desk.note = "Finish or cancel the current background task first."
            return
        }
        guard highlightTask == nil, captionTask == nil, beatTask == nil, cropTask == nil,
              let source = desk.captureScanSource() else { return }
        highlightTask = Task {
            await desk.scanHighlights(profile: profile, source: source)
            highlightTask = nil
        }
    }

    private func startCaptions(_ localeIdentifier: String) {
        guard desk.scanStatus == nil else {
            desk.note = "Finish or cancel the current background task first."
            return
        }
        guard highlightTask == nil, captionTask == nil, beatTask == nil, cropTask == nil,
              let source = desk.captureScanSource() else { return }
        captionTask = Task {
            await desk.autoCaptions(localeIdentifier: localeIdentifier, source: source)
            captionTask = nil
        }
    }

    private func beatGuideAccess(iconOnly:Bool)->some View {
        BeatGuideAccess(label:{
            if iconOnly {
                Image(systemName:"metronome")
                    .foregroundStyle(palette.mint)
                    .frame(width:44,height:44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Cut to beats")
            } else {
                ShelfTile(title:"Cut to beats",icon:"metronome",accent:desk.beatGuide != nil ? palette.mint : palette.lavender)
            }
        },panel:{beatWorkshopContent})
            .accessibilityIdentifier(iconOnly ? "beat.guide.timeline" : "beat.guide.shelf")
            .accessibilityHint("Detect beats in audio and cut a picture at a measured marker")
    }

    private var beatWorkshopContent: some View {
        let canScan=desk.busy==nil && desk.scanStatus==nil && !desk.backgroundRenderActive
        let sources=desk.ordered.filter { clip in
            !clip.reversed && desk.asset(clip).map { $0.kind == .video || $0.kind == .audio } == true
        }
        return VStack(alignment:.leading,spacing:9) {
            Label("Cut to beats",systemImage:"metronome").font(.headline)
            Text("Make a video change on a drum hit or other clear sound. Detect beats first, then choose a picture and a cut point.")
                .font(.caption).foregroundStyle(.secondary)
            Text("1 · Choose music or a video with sound").font(.caption.weight(.semibold))
            if desk.scanningBeats {
                HStack { ProgressView(); Text("Detecting beats…") }.font(.caption)
                Text("You can close this panel while the scan runs.").font(.caption2).foregroundStyle(.secondary)
            } else if sources.isEmpty {
                Text("Add a video or audio clip to find its rhythm.").font(.caption).foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach(sources,id:\.id) { clip in
                        Button {
                            desk.choose(clip)
                            startBeatScan()
                        } label: { Label(desk.asset(clip)?.filename ?? "Source clip",systemImage:"waveform") }
                    }
                } label: {
                    Label(LocalizedStringKey(desk.beatGuide == nil ? "Detect beats" : "Scan another source"),systemImage:"waveform.path")
                        .frame(maxWidth:.infinity,minHeight:44)
                }.buttonStyle(.bordered).disabled(!canScan)
                Text("Analysis creates markers only; it does not change the video.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if let guide=desk.beatGuide {
                let targets=desk.ordered.compactMap { clip -> BeatCutTarget? in
                    guard let asset=desk.asset(clip),asset.kind == .video || asset.kind == .image,
                          !guide.markers(inside:clip).isEmpty else{return nil}
                    return BeatCutTarget(clip:clip,name:asset.filename+" · "+String(localized:"Lane")+" "+String(clip.track))
                }
                BeatGuidePanel(guide:guide,observationCount:desk.beatResult?.observationCount ?? 0,
                    sourceName:desk.asset(guide.sourceClip)?.filename ?? "Source clip",
                    selected:desk.selection,pictureTargets:targets,splitAtMarker:{tick,clip,expected in
                        let epoch=desk.workspaceEpoch
                        Task { await desk.splitOnMeasuredBeat(tick,target:clip,guide:expected,epoch:epoch) }
                    },waitingForSeek:desk.seekPending,
                    canNavigate:desk.busy==nil,canEdit:desk.busy==nil && !desk.backgroundRenderActive,
                    canClear:desk.busy==nil && desk.scanStatus==nil,
                    previous:{desk.navigateBeat(forward:false)},next:{desk.navigateBeat(forward:true)},
                    split:{Task{await desk.splitOnBeat()}},clear:{desk.clearBeatGuide()})
            }
            if let notice=desk.beatNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            } else if let notice=desk.scanNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func startBeatScan() {
        guard desk.scanStatus == nil else {
            desk.note = "Finish or cancel the current background task first."
            return
        }
        guard highlightTask == nil, captionTask == nil, beatTask == nil, cropTask == nil,
              let source = desk.captureScanSource() else { return }
        beatTask = Task {
            await desk.findBeats(source: source)
            beatTask = nil
        }
    }

    private func startSmartCrop() {
        guard desk.scanStatus == nil else {
            desk.note = "Finish or cancel the current background task first."
            return
        }
        guard highlightTask == nil, captionTask == nil, beatTask == nil, cropTask == nil,
              let source = desk.captureScanSource(forCrop: true), source.asset.kind != .audio else { return }
        cropTask = Task {
            await desk.scanSmartCrop(source: source)
            cropTask = nil
        }
    }

    private func openFraming(_ clip:Clip,asset:MediaAsset) {
        guard let source=desk.captureScanSource(forCrop:true),source.clip==clip,
              source.asset==asset,source.key != nil else {
            desk.note=DeskError.selectionChanged.localizedDescription
            return
        }
        desk.pausePreview()
        framing=FramingSheet(source:source)
    }

    private func openCropReview() {
        guard let review = desk.takeCropReview() else { return }
        desk.pausePreview()
        framing = FramingSheet(source:review.source,cropReview:review)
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
            ShelfTile(title: "Auto captions", icon: "captions.bubble", accent: palette.mint)
        }.buttonStyle(.plain)
            .accessibilityHint("Choose speech language for on-device captions, up to 60 seconds")
    }

    private func chooseGroup(_ group: ToolGroup) {
        if reduceMotion {
            toolGroup = group
            compactToolsOpen = true
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                toolGroup = group
                compactToolsOpen = true
            }
        }
    }

    private func toggleCompactTools() {
        if reduceMotion { compactToolsOpen.toggle() }
        else { withAnimation(.easeInOut(duration: 0.16)) { compactToolsOpen.toggle() } }
    }

    private func groupButton(_ group: ToolGroup) -> some View {
        let active = group == shownGroup
        return Button { chooseGroup(group) } label: {
            HStack(spacing: 5) {
                Image(systemName: group.icon).font(.caption)
                Text(LocalizedStringKey(group.rawValue)).font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.75)
            }.foregroundStyle(active ? palette.mint : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(active ? palette.mint.opacity(0.14) : palette.ground,
                            in: RoundedRectangle(cornerRadius: 9))
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
    }

    @ViewBuilder private func groupRail(landscapeGrid: Bool = false) -> some View {
        if typeSize.isAccessibilitySize || landscapeGrid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 118 : 94), spacing: 5)], spacing: 5) {
                ForEach(availableGroups, id: \.self) { groupButton($0) }
            }
        } else {
            HStack(spacing: 5) {
                ForEach(availableGroups, id: \.self) { groupButton($0) }
            }
        }
    }

    private func shelfColumns(for group: ToolGroup, clip: Clip) -> [GridItem] {
        let count: Int
        switch group {
        case .edit: count = 4
        case .frame: count = min(3, 2 + (clip.visualLayout == nil ? 0 : 1) + (clip.reversed ? 0 : 3))
        case .ai: count = 3
        case .audio: count = 3
        }
        // Two larger targets in accessibility sizes, otherwise make the
        // real actions fill the rail rather than reserving empty columns.
        return Array(repeating: GridItem(.flexible(), spacing: 6),
                     count: typeSize.isAccessibilitySize ? min(2, count) : count)
    }

    private func toolShelf(collapsible: Bool = false, landscapeGrid: Bool = false, compactRail: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if let clip = desk.selection, let asset = desk.asset(clip) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text("SELECTED").font(.caption2.monospaced().weight(.bold))
                        .foregroundStyle(palette.mint)
                    Text(asset.filename).font(.caption.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 3)
                    Text(timeLabel(Double(clip.timelineDurationTicks) / scale))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    workspaceImportButton(identifier: "workspace.add.tools")
                    if collapsible {
                        Button(action: toggleCompactTools) {
                            Image(systemName: compactToolsOpen ? "chevron.down" : "chevron.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }.buttonStyle(.plain)
                            .accessibilityLabel(compactToolsOpen ? "Collapse editing tools" : "Expand editing tools")
                    }
                }
                groupRail(landscapeGrid: landscapeGrid)
                if !collapsible || compactToolsOpen {
                    if compactRail {
                        ScrollView(.horizontal, showsIndicators: true) {
                            HStack(spacing: 6) { tools(for: shownGroup, clip: clip) }
                                .environment(\.compactShelfRail, true)
                        }.frame(height: 70)
                    } else if landscapeGrid {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 106), spacing: 6)], spacing: 6) {
                            tools(for: shownGroup, clip: clip, inlineControls: true)
                        }
                    } else if !typeSize.isAccessibilitySize && (shownGroup == .frame || shownGroup == .edit) {
                        ScrollView(.horizontal, showsIndicators: true) {
                            HStack(spacing: 6) { tools(for: shownGroup, clip: clip) }
                        }
                    } else {
                        LazyVGrid(columns: shelfColumns(for: shownGroup, clip: clip), spacing: 6) {
                            tools(for: shownGroup, clip: clip)
                        }
                    }
                    if !compactRail && shownGroup == .ai {
                        Text("Motion picks works without sound · Game events reads on-screen text")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else if !compactRail && shownGroup == .audio {
                        Text("Speech ≤60 sec · Beat guide ≤5 min · On-device")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else if !compactRail && shownGroup == .frame {
                        let framingStatus = clip.visualLayout.map { $0.webcam == nil ? "Custom crop applied" : "MultiView applied" }
                        let gradeStatus = clip.colorGrade?.isNeutral == false ? "Color grade applied" : nil
                        let keyStatus = clip.chromaKey == nil ? nil : "Green screen applied"
                        let privacyStatus = clip.privacyMask == nil ? nil : "Privacy mask applied"
                        let repairStatus = clip.cleanPlate == nil ? nil : "Background repair applied"
                        let status = [framingStatus, gradeStatus, keyStatus, privacyStatus, repairStatus].compactMap { $0 }.joined(separator: " · ")
                        if !status.isEmpty {
                            Text(status).font(.caption2).foregroundStyle(palette.mint)
                        }
                    }
                }
            }
        }.padding(9)
            .background(palette.panel, in: RoundedRectangle(cornerRadius: 15))
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(palette.hairline) }
    }

    private func tool(_ title: String, icon: String, accent: Color = .white,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ShelfTile(title: title, icon: icon, accent: accent)
                .frame(minWidth: typeSize.isAccessibilitySize || ![ToolGroup.edit, .frame].contains(shownGroup) ? nil : 100)
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func tools(for group: ToolGroup, clip: Clip, inlineControls: Bool = false) -> some View {
        switch group {
        case .edit:
            if desk.asset(clip)?.kind == .image {
                tool("Duration", icon: "timer") {
                    desk.pausePreview()
                    if inlineControls { openInlineDuration(clip) }
                    else { durationPhoto = clip }
                }
            } else {
                tool("Trim", icon: "slider.horizontal.3") {
                    desk.pausePreview(); trimming = clip
                }
            }
            if desk.asset(clip)?.kind != .image && !clip.reversed {
                Menu {
                    Button { Task { await desk.playbackSpeed(clip, speed: nil) } } label: {
                        Label("1×", systemImage: clip.playbackSpeed == nil && clip.velocityPlan == nil ? "checkmark" : "speedometer")
                    }
                    ForEach(PlaybackSpeed.allCases, id: \.self) { speed in
                        Button { Task { await desk.playbackSpeed(clip, speed: speed) } } label: {
                            Label(speed.label, systemImage: clip.playbackSpeed == speed ? "checkmark" : "speedometer")
                        }.disabled(speed.duration(forSourceTicks: clip.sourceDurationTicks) == nil)
                    }
                    Button("Edit velocity", systemImage: "waveform.path") { openVelocity(clip, inline: inlineControls) }
                    Section("Stepped velocity") {
                        ForEach(VelocityPreset.allCases, id: \.self) { preset in
                            Button(preset.label, systemImage: "waveform.path") {
                                Task { await desk.applyVelocity(clip, preset: preset) }
                            }.disabled(preset.plan(sourceDuration: clip.sourceDurationTicks) == nil)
                        }
                    }
                } label: {
                    ShelfTile(title: "Speed " + (clip.velocityPlan != nil ? "Velocity" : (clip.playbackSpeed?.label ?? "1×")), icon: "speedometer", accent: palette.mint)
                        .frame(minWidth: typeSize.isAccessibilitySize ? nil : 100)
                }.buttonStyle(.plain)
                    .accessibilityHint("Change playback speed and move later clips on this lane. Undo restores changes.")
            }
            Menu {
                Button("Move earlier", systemImage: "arrow.left") { Task { await desk.moveSelected(.earlier) } }
                    .disabled(!desk.project.clips.contains { $0.track == clip.track && $0.timelineStartTicks < clip.timelineStartTicks })
                Button("Move later", systemImage: "arrow.right") { Task { await desk.moveSelected(.later) } }
                    .disabled(!desk.project.clips.contains { $0.track == clip.track && $0.timelineStartTicks > clip.timelineStartTicks })
                Button(role: .destructive) {
                    Task { await desk.rippleRemove() }
                } label: { Label("Delete and close gap", systemImage: "scissors") }
            } label: {
                ShelfTile(title: "Arrange", icon: "arrow.left.arrow.right", accent: palette.mint)
                    .frame(minWidth: typeSize.isAccessibilitySize ? nil : 100)
            }.buttonStyle(.plain)
                .accessibilityHint("Reorder or ripple-delete the selected clip on this lane. Undo restores changes.")
            tool("Split here", icon: "scissors") { Task { await desk.split() } }
                .disabled(desk.seekPending).opacity(desk.seekPending ? 0.5 : 1)
            if desk.asset(clip)?.kind == .video && !clip.reversed {
                Menu {
                    Section("Freeze visible frame · shifts all lanes") {
                        ForEach(FreezeFrameInsertion.durations, id: \.self) { duration in
                            Button(String(format: "%.1f s", Double(duration)/Double(Project.timescale))) {
                                Task { await desk.freezeFrame(clip, duration: duration) }
                            }
                        }
                    }
                    Text("Clean picture only; captions and audio pause during the hold.")
                } label: {
                    ShelfTile(title: "Freeze", icon: "pause.rectangle", accent: palette.mint)
                }.buttonStyle(.plain)
                    .disabled(desk.seekPending)
                    .accessibilityHint("Insert a silent freeze frame and shift all later tracks equally. Undo restores the timeline.")
            }
            tool("Duplicate", icon: "plus.square.on.square") { Task { await desk.duplicate() } }
            if desk.project.containsGaps(on: clip.track) {
                CloseGapsTile { Task { await desk.closeGaps(clip) } }
                    .frame(minWidth: typeSize.isAccessibilitySize ? nil : 100)
            }
            if desk.asset(clip)?.kind != .audio && clip.track == 0 {
                TransitionTile(project:desk.project,clip:clip,epoch:desk.workspaceEpoch) { selected,style,duration,expected,epoch in
                    Task { await desk.applyTransition(selected,style:style,duration:duration,expected:expected,epoch:epoch) }
                }
            }
            tool("Remove", icon: "minus.circle", accent: Color(red: 1, green: 0.52, blue: 0.54)) {
                Task { await desk.remove() }
            }.accessibilityHint("Remove selected clip; Undo restores it")
        case .frame:
            if !clip.reversed {
                let photo = desk.asset(clip)?.kind == .image
                tool(photo ? "Edit photo" : "Edit source frame", icon: "camera.filters", accent: palette.mint) {
                    studio = desk.studioRequest(for: clip)
                }.disabled(!photo && desk.seekPending)
                MotionMenu(clip: clip, photoCount: desk.project.unanimatedPhotoCount(on: clip.track),
                           apply: { preset in Task { await desk.applyMotion(clip, preset: preset) } },
                           applyCurve: { curve in Task { await desk.applyCameraCurve(clip, curve: curve) } },
                           animate: { pattern in Task { await desk.animatePhotos(clip, pattern: pattern) } })
                    .frame(minWidth: typeSize.isAccessibilitySize ? nil : 100)
            }
            tool("Smart crop", icon: "crop", accent: palette.mint) { startSmartCrop() }
            if !clip.reversed {
                if desk.asset(clip)?.kind == .video {
                    tool("Subject cutout",icon:"person.crop.rectangle.badge.plus",accent:clip.subjectMatte == nil ? palette.lavender : palette.mint) {
                        if let asset=desk.asset(clip) {
                            desk.pausePreview();subjectRequest=VideoSubjectRequest(clip:clip,asset:asset)
                        }
                    }.accessibilityHint("Select a foreground subject and replace its background with project media")
                    tool("Background repair", icon: "eraser", accent: clip.cleanPlate == nil ? palette.lavender : palette.mint) {
                        if let asset = desk.asset(clip) {
                            desk.pausePreview()
                            cleanPlateRequest = PrivacyMaskRequest(clip: clip, asset: asset)
                        }
                    }.disabled(clip.subjectMatte != nil).accessibilityHint("Replace a static background region from a real clean source frame")
                }
                tool("Privacy mask", icon: "eye.slash", accent: clip.privacyMask == nil ? palette.lavender : palette.mint) {
                    if let asset = desk.asset(clip), asset.kind != .audio {
                        desk.pausePreview()
                        privacyMaskRequest = PrivacyMaskRequest(clip: clip, asset: asset)
                    }
                }.accessibilityHint("Blur, pixelate or cover a selected region; optionally track it locally")
                tool("Green screen", icon: "person.crop.rectangle", accent: clip.chromaKey != nil ? palette.mint : palette.lavender) {
                    if let asset = desk.asset(clip), asset.kind != .audio {
                        desk.pausePreview()
                        greenScreenRequest = GreenScreenRequest(clip: clip, asset: asset)
                    }
                }.disabled(clip.hasPictureEffects || clip.subjectMatte != nil)
                    .accessibilityHint(clip.hasPictureEffects ? "Remove video effect before applying green screen" : "Preview and remove a green backdrop with adjustable edge softness")
                tool("Overlay at playhead", icon: "square.on.square") {
                    Task { await desk.moveToOverlay() }
                }.disabled(desk.seekPending).accessibilityHint("Move selected picture to a free overlay lane at the paused playhead without duplicating sound")
                tool("Color grade", icon: "circle.lefthalf.filled",
                     accent: clip.colorGrade?.isNeutral == false ? palette.mint : palette.lavender) {
                    if let asset = desk.asset(clip), asset.kind != .audio {
                        desk.pausePreview()
                        colorGradeRequest = ColorGradeRequest(clip: clip, asset: asset)
                    }
                }.accessibilityHint("Review editable exposure, contrast, saturation, warmth and color looks")
                if clip.chromaKey == nil {
                    tool("Video effects", icon: "sparkles",
                         accent: clip.hasPictureEffects ? palette.mint : palette.lavender) {
                        if let asset = desk.asset(clip), asset.kind != .audio {
                            desk.pausePreview()
                            timedEffectRequest = ColorGradeRequest(clip: clip, asset: asset)
                        }
                    }.accessibilityHint("Source-timed glow, RGB split, camera shake and camera blur")
                }
            }
            tool("Framing", icon: "rectangle.split.1x2") {
                if let asset = desk.asset(clip) {
                    openFraming(clip,asset:asset)
                }
            }
            if clip.visualLayout != nil {
                tool("Reset frame", icon: "arrow.counterclockwise") {
                    guard let source=desk.captureScanSource(forCrop:true),source.clip==clip,
                          source.key != nil else {
                        desk.note=DeskError.selectionChanged.localizedDescription
                        return
                    }
                    Task { await desk.applyFraming(source,layout:nil) }
                }
            }
        case .ai:
            if let asset=desk.asset(clip),asset.kind == .video,!clip.reversed {
                tool("Subject cutout",icon:"person.crop.rectangle.badge.plus",accent:palette.mint) {
                    desk.pausePreview();subjectRequest=VideoSubjectRequest(clip:clip,asset:asset)
                }
            }
            tool("Motion picks", icon: "film.stack", accent: palette.mint) {
                startAnalysis(.motionPicks)
            }.accessibilityHint("Find active shots without requiring sound; create a reviewable fifteen second draft")
            tool("Highlights", icon: "sparkle.magnifyingglass", accent: palette.mint) {
                startAnalysis(.highlights)
            }.accessibilityHint("Review potential moments from sound and motion")
            tool("Quiet gaps", icon: "waveform.path", accent: palette.lavender) {
                startAnalysis(.removeSilence)
            }.accessibilityHint("Review a shorter montage without deleting original media or clips")
            tool("Game events", icon: "text.viewfinder", accent: palette.mint) {
                startAnalysis(.gameEvents)
            }.accessibilityHint("New event text plus sound or motion; review candidates first")
        case .audio:
            tool("Mix", icon: "slider.horizontal.3", accent: palette.mint) {
                if let asset = desk.asset(clip), asset.kind != .image, !clip.reversed {
                    desk.pausePreview()
                    audioMixRequest = AudioMixRequest(clip: clip, asset: asset)
                }
            }.accessibilityHint("Set volume, mute and clip-relative fades. Changes apply after review.")
            captionMenu
            beatGuideAccess(iconOnly:false)
        }
    }

    private func busyOverlay(_ busy: String) -> some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
            VStack(spacing: 11) {
                HStack(spacing: 10) {
                    ProgressView().tint(palette.mint)
                    Text(LocalizedStringKey(busy)).font(.headline.weight(.semibold))
                }.accessibilityElement(children: .combine)
                Button("Cancel") { desk.cancelOperation() }.frame(minHeight: 44)
                Button("Cancel & go to Projects") { openProjects() }
                    .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            }.padding(20).frame(maxWidth: 300)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 18))
                .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(palette.hairline) }
                .padding(20)
        }
    }
}
