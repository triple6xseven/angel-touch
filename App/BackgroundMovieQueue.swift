// SPDX-License-Identifier: MIT
@preconcurrency import AVFoundation
import SwiftUI
import UIKit
import Photos
import EditingCore

struct BackgroundMovieReceipt: Identifiable {
    let id: UUID
    let snapshot: BackgroundExportSnapshot
    let url: URL
}

@MainActor
final class BackgroundMovieQueue: ObservableObject {
    enum Phase: Equatable { case preparing, rendering, checking }
    @Published private(set) var phase: Phase?
    @Published private(set) var issue: String?
    @Published private(set) var active: BackgroundExportSnapshot?
    @Published private(set) var running = false
    @Published private(set) var saving: UUID?
    @Published private(set) var saved: UUID?
    @Published private(set) var state = ExportQueueStore()
    @Published private(set) var loading = false
    @Published private(set) var needsRecovery = false
    @Published private(set) var attempt: UUID?
    @Published private(set) var sourceRevision = UUID()
    @Published var nextPresets: [ExportPreset] = [.original]

    var jobs: [ExportJob] { state.jobs }
    var receipts: [BackgroundMovieReceipt] {
        guard let files else { return [] }
        return jobs.compactMap { job in
            guard job.status == .completed else { return nil }
            return BackgroundMovieReceipt(id: job.id, snapshot: job.snapshot, url: files.output(job))
        }
    }

    var activityStatus: ActivityDockFeed.ExportStatus {
        .init(running: running, paused: state.paused, hasActiveJob: active != nil || attempt != nil,
              hasActivePhase: phase != nil, stopping: stopping,
              waiting: jobs.lazy.filter { $0.status.queued }.count,
              ready: files == nil ? 0 : jobs.lazy.filter { $0.status == .completed }.count,
              hasIssue: issue != nil)
    }

    var ready: Bool { files != nil && !loading }
    var stopping: Bool { running && cancellationReason != nil }
    var availableStageSlots: Int { stopping ? 0 : max(0, state.freeSlots - (running ? 0 : nextPresets.count)) }

    private let directory: URL?
    private var loadingTask: Task<(ExportMovieFiles, ExportQueueStore), Error>?
    private var loadID: UUID?
    private var files: ExportMovieFiles?
    private var operation: Task<Void, Never>?
    private var onDrained: (() -> Void)?
    private var previewDrain: Task<Void, Never>?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var cancellationReason: String?

#if DEBUG
    private var usesDefaultDirectory = false
    private(set) var debugFailureDiagnostic: String?
    private(set) var debugCompletedNativeDecodeRecovery: Bool?
    var debugCaptionPicturePrefix: URL?
    var debugBeforePublication: (() throws -> Void)?
    func debugStorage() throws -> ExportMovieFiles {
        guard let files, !running else { throw ExportIssue.state }
        return files
    }
    func debugReopen() throws {
        state = try debugStorage().restore()
    }
    // The existing editor qualification builds a second default queue and
    // removes its own receipt folders. Keep it away from a user's journal.
    var debugSnapshot: ((BackgroundExportSnapshot) async -> Void)? {
        didSet {
            guard debugSnapshot != nil, usesDefaultDirectory, !running else { return }
            usesDefaultDirectory = false
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("AngelMovieProbe-" + UUID().uuidString, isDirectory: true)
            files = try? ExportMovieFiles(directory: folder)
            state = ExportQueueStore()
        }
    }
    func waitForCurrent() async {
        while let current = operation { await current.value }
    }
#endif

    init(directory: URL? = nil) {
        self.directory = directory
#if DEBUG
        usesDefaultDirectory = directory == nil
#endif
        // Explicit directories belong to isolated qualification hosts. The
        // production app does no journal, project or movie I/O at startup.
        guard let directory else { return }
        do {
            let storage = try ExportMovieFiles(directory: directory)
            state = try storage.restore()
            files = storage
        } catch { failedToOpen(error) }
    }

    private func failedToOpen(_ error: Error) {
        let storage = try? ExportMovieFiles(directory: directory)
        needsRecovery = storage?.hasJournal == true
        issue = needsRecovery ? "Cannot open the saved queue. The original journal and movies are intact." :
            error.localizedDescription
    }

    @discardableResult
    func loadIfNeeded() async -> Bool {
        guard files == nil else { return true }
        guard !needsRecovery else { return false }
        if loadingTask == nil {
            loading = true
            loadID = UUID()
            let folder = directory
            loadingTask = Task.detached(priority: .userInitiated) {
                let storage = try ExportMovieFiles(directory: folder)
                return (storage, try storage.restore())
            }
        }
        guard let task = loadingTask, let id = loadID else { return false }
        let result = await task.result
        // The studio and the first editor submission can await the same load.
        if loadID == id {
            loadingTask = nil
            loadID = nil
            loading = false
            switch result {
            case .success(let archive):
                files = archive.0
                state = archive.1
                issue = nil
            case .failure(let error): failedToOpen(error)
            }
        }
        return files != nil
    }

    func preserveAndRestart() {
        guard needsRecovery, files == nil, !running, !loading else { return }
        do {
            let storage = try ExportMovieFiles(directory: directory)
            try storage.setAsideJournal()
            state = ExportQueueStore()
            files = storage
            issue = nil
            needsRecovery = false
        } catch { issue = error.localizedDescription }
    }

    /// The editor owns the existing foreground-export / Fast Crop exclusion.
    /// Hold its callback across the entire batch, including pauses.
    @discardableResult
    func start(_ snapshot: BackgroundExportSnapshot, afterPreviewDrain drain: Task<Void, Never>? = nil,
               onFinished: (() -> Void)? = nil) -> Bool {
        guard !running else { return false }
        guard !needsRecovery else {
            issue = "Open Background exports to recover the queue before submitting a movie."
            return false
        }
        issue = nil
        let identity: Data
        do { identity = try captureSource(snapshot) }
        catch { issue = error.localizedDescription; return false }
        let requested = nextPresets
        if files == nil {
            // Opening the journal is a separate cancellable operation. Its
            // button must not outlive the transition to the first render.
            attempt = UUID()
            running = true
            cancellationReason = nil
            onDrained = onFinished
            previewDrain = drain
            phase = .preparing
            active = snapshot
            operation = Task { [self] in
                let loaded = await loadIfNeeded()
                attempt = nil
                active = nil
                phase = nil
                operation = nil
                if cancellationReason != nil {
                    if loaded { interruptWaiting() }
                    releaseLane()
                    return
                }
                guard loaded, !Task.isCancelled,
                      admitCapture(snapshot, identity: identity, presets: requested) else {
                    releaseLane()
                    return
                }
                schedule()
            }
            return true
        }
        guard admitCapture(snapshot, identity: identity, presets: requested) else { return false }
        return resume(afterPreviewDrain: drain, onFinished: onFinished)
    }

    private func admitCapture(_ snapshot: BackgroundExportSnapshot, identity: Data,
                              presets: [ExportPreset]) -> Bool {
        guard !state.paused else { issue = ExportIssue.paused.localizedDescription; return false }
        let name = title(snapshot)
        guard change({ candidate, files in
            try candidate.submit(snapshot, title: name, sourceIdentity: identity, presets: presets,
                                 availableBytes: files.availableBytes())
        }) else { return false }
        nextPresets = [.original]
        return true
    }

    /// Host handoff for a previously staged batch. Called only after the
    /// editor has acquired the same resources as the standard Start action.
    @discardableResult
    func resume(afterPreviewDrain drain: Task<Void, Never>? = nil, onFinished: (() -> Void)? = nil) -> Bool {
        guard !running, !state.paused, jobs.contains(where: { $0.status.queued }) else { return false }
        onDrained = onFinished
        previewDrain = drain
        running = true
        schedule()
        return running
    }

    private func title(_ snapshot: BackgroundExportSnapshot) -> String {
        if let document = try? WorkspaceProjects.url(for: snapshot.projectKey) {
            let url = document.deletingPathExtension().appendingPathExtension("title")
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
               values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize,
               size <= 512, let text = try? String(contentsOf: url, encoding: .utf8),
               let title = WorkspaceProjects.validTitle(text) { return title }
        }
        if let name = snapshot.project.assets.first?.filename,
           let title = WorkspaceProjects.validTitle(URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent) {
            return title
        }
        return "Untitled project"
    }

    /// A rejected retry or variant leaves the job list unchanged. Invalidate
    /// any labels computed before the failure even if the sheet stays open.
    private func captureSource(_ snapshot: BackgroundExportSnapshot, expected: Data? = nil) throws -> Data {
        do {
            let identity = try ExportFileStamp.capture(snapshot)
            if let expected, identity != expected { throw ExportIssue.source }
            return identity
        } catch {
            if !(error is CancellationError) { sourceRevision = UUID() }
            throw error
        }
    }

    func verifySourceForUse(_ job: ExportJob) async throws {
        do { try await ExportFileStamp.verifyOffMain(job) }
        catch {
            if !(error is CancellationError) { sourceRevision = UUID() }
            throw error
        }
    }

    @discardableResult
    func enqueue(_ snapshot: BackgroundExportSnapshot, presets: [ExportPreset],
                 expectedIdentity: Data? = nil) -> Bool {
        guard !stopping else { return false }
        let earlier = jobs.first { $0.snapshot == snapshot }
        let name = earlier?.title ?? title(snapshot)
        let reserve = running ? 0 : nextPresets.count
        let accepted = change { candidate, files in
            let identity = try captureSource(snapshot, expected: expectedIdentity ?? earlier?.sourceIdentity)
            try candidate.enqueue(snapshot, title: name, sourceIdentity: identity, presets: presets,
                                  availableBytes: files.availableBytes(), reservingSlots: reserve)
        }
        if accepted { schedule() }
        return accepted
    }

    @discardableResult
    func retry(_ id: UUID) -> Bool {
        guard !stopping else { return false }
        let reserve = running ? 0 : nextPresets.count
        let accepted = change { candidate, files in
            guard let job = candidate.jobs.first(where: { $0.id == id }) else { throw ExportIssue.state }
            _ = try captureSource(job.snapshot, expected: job.sourceIdentity)
            try candidate.retry(id, availableBytes: files.availableBytes(), reservingSlots: reserve)
        }
        if accepted { schedule() }
        return accepted
    }

    @discardableResult
    func swapWaiting(earlier: UUID, later: UUID) -> Bool {
        guard !stopping else { return false }
        return change { candidate, _ in
            try candidate.swapWaiting(earlier: earlier, later: later)
        }
    }

    func pause(_ value: Bool) {
        guard !stopping else { return }
        if change({ candidate, _ in candidate.paused = value }) { schedule() }
    }

    /// SwiftUI can deliver a row action after the worker advances. A button
    /// for the previous job must never cancel another member of the batch.
    func cancel(attempt id: UUID) {
        guard attempt == id, !stopping else { return }
        cancel()
    }

    /// Unscoped cancellation belongs to the host and explicit batch stops.
    func cancel(reason: String? = nil) {
        guard running else { return }
        operation?.cancel()
        if let reason {
            cancellationReason = reason
            // Expiration / memory warnings also stop the remainder of this run.
            issue = reason
            if files != nil { interruptWaiting() }
            if operation == nil { releaseLane() }
        }
    }

    private func interruptWaiting() {
        guard let files else { return }
        state.interruptWaiting()
        do { try files.save(state) }
        catch { issue = error.localizedDescription }
    }

    @discardableResult
    func savePreset(_ name: String, width: Int, height: Int) -> Bool {
        change { candidate, _ in
            try candidate.save(ExportPreset(name: name, width: width, height: height))
        }
    }

    func forget(_ preset: ExportPreset) {
        if change({ candidate, _ in candidate.forget(preset) }) {
            nextPresets.removeAll { $0 == preset }
            if nextPresets.isEmpty { nextPresets = [.original] }
        }
    }

    func dismissIssue() { issue = nil }

    func refresh() {
        guard let files, jobs.contains(where: { $0.status == .completed && !files.verified($0) }) else { return }
        // Suppress stale receipts even when the device cannot save the update.
        state.refresh(files.verified)
        do { try files.save(state) }
        catch { issue = error.localizedDescription }
    }

    func remove(_ id: UUID) {
        guard jobs.first(where: { $0.id == id })?.status != .completed else { return }
        if change({ candidate, _ in try candidate.remove(id) }) { schedule() }
    }

    /// Only after explicit user confirmation. A native share sheet is modal
    /// and holds the receipt until it closes. Photos may continue in the background.
    func removeReceipt(_ id: UUID) {
        guard saving != id, let files, let job = jobs.first(where: { $0.id == id }),
              files.verified(job) else { refresh(); return }
        do {
            try files.discard(job)
            try state.remove(id)
            try files.save(state)
        } catch { refresh(); issue = error.localizedDescription }
    }

    /// A valid movie can survive a journal failure. Only per-file certificates,
    /// never a filename or folder name alone, can authorize recovery actions.
    func recoveryList() async throws -> [ExportStorageMovie] {
        guard let files, !running else { return [] }
        let completed = Set(jobs.filter { $0.status == .completed }.map(\.id))
        let worker = Task.detached(priority: .utility) {
            try files.recoveredMovies(excluding: completed)
        }
        let results = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        guard !running else { return [] }
        let current = Set(jobs.filter { $0.status == .completed }.map(\.id))
        return results.filter { !current.contains($0.id) }
    }

    func verifiedRecovery(_ movie: ExportStorageMovie) -> URL? {
        guard !running, !jobs.contains(where: { $0.id == movie.id && $0.status == .completed }),
              files?.verified(movie) == true else {
            issue = ExportIssue.result.localizedDescription
            return nil
        }
        return movie.url
    }

    func removeRecovery(_ movie: ExportStorageMovie) -> Bool {
        guard let files, verifiedRecovery(movie) != nil else { return false }
        do {
            try files.discard(movie)
            return true
        } catch { issue = error.localizedDescription; return false }
    }

    func verifiedReceipt(_ id: UUID) -> BackgroundMovieReceipt? {
        guard let job = jobs.first(where: { $0.id == id }), files?.verified(job) == true else {
            refresh()
            issue = ExportIssue.result.localizedDescription
            return nil
        }
        return receipts.first { $0.id == id }
    }

    func saveToPhotos(_ id: UUID) async {
        guard saving == nil, verifiedReceipt(id) != nil else { return }
        saving = id
        saved = nil
        defer { saving = nil }
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .addOnly) }
        guard status == .authorized || status == .limited else {
            issue = "Allow Add Photos in Settings to save a copy."
            return
        }
        guard let url = verifiedReceipt(id)?.url else { return }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
            }
            saved = id
        } catch { issue = error.localizedDescription }
    }

    @discardableResult
    private func change(_ update: (inout ExportQueueStore, ExportMovieFiles) throws -> Void) -> Bool {
        guard let files else { issue = ExportIssue.archive.localizedDescription; return false }
        do {
            var candidate = state
            try update(&candidate, files)
            try files.save(candidate)
            state = candidate
            issue = nil
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    private func schedule() {
        guard running, operation == nil, let files else { return }
        guard jobs.contains(where: { $0.status.queued }) else { releaseLane(); return }
        guard !state.paused else { return }
        var candidate = state
        guard let job = candidate.beginNext() else { releaseLane(); return }
        // A persisted waiting job and a running job both recover as interrupted.
        // Intermediate progress therefore needs no additional journal write.
        state = candidate
        active = job.snapshot
        attempt = job.id
        cancellationReason = nil
        phase = .preparing
        background = UIApplication.shared.beginBackgroundTask(withName: "Angel background movie") { [weak self] in
            Task { @MainActor in
                guard let self, self.attempt == job.id else { return }
                self.cancel(reason: "Background time ended. Retry when you return.")
                self.finishGracePeriod()
            }
        }
        operation = Task { [self] in await render(job, files: files) }
    }

    private func render(_ job: ExportJob, files: ExportMovieFiles) async {
        var created = false
        var published = false
        var stopBatch = false
        defer {
            if created && !published {
                do { try files.discard(job) } catch { issue = error.localizedDescription }
            }
            active = nil
            attempt = nil
            phase = nil
            operation = nil
            finishGracePeriod()
            if stopBatch { interruptWaiting() }
            if stopBatch || cancellationReason != nil { releaseLane() } else { schedule() }
        }
        do {
#if DEBUG
            debugFailureDiagnostic = nil
            debugCompletedNativeDecodeRecovery = nil
#endif
            // Cancellation is only a request. Do not prepare a new graph while
            // a previously cancelled private preview still owns media resources.
            await previewDrain?.value
            previewDrain = nil
            try Task.checkCancellation()
#if DEBUG
            if let debugSnapshot { await debugSnapshot(job.snapshot) }
#endif
            try Task.checkCancellation()
            try await verifySourceForUse(job)
            try await files.prepareReceipt(job)
            try Task.checkCancellation()
            try state.checkCapacity(files.availableBytes())
            let project = try job.renderProject()
            let caption: CaptionBurnPlan?
            if let style = job.snapshot.captionStyle {
                guard let plan = try CaptionBurnPlan.make(project: project, style: style)
                else { throw BackgroundExportSnapshot.Issue.noCaptions }
                caption = plan
            } else { caption = nil }
            let render = try await MediaPipeline.prepare(project, fullResolutionStills: true)
            try Task.checkCancellation()
            try state.advance(job.id, to: .rendering)
            phase = .rendering
            let url = try files.create(job)
            created = true
#if DEBUG
            let prefix = debugCaptionPicturePrefix
            debugCaptionPicturePrefix = nil
            var usedDecodeRecovery: Bool?
            try await MediaPipeline.export(render, to: url, captionPlan: caption, queuedCoverageRecovery: true,
                                           debugCaptionPicturePrefix: prefix,
                                           debugNativeDecodeRecovery: { usedDecodeRecovery = $0 })
#else
            try await MediaPipeline.export(render, to: url, captionPlan: caption, queuedCoverageRecovery: true)
#endif
            try files.pinOutput(job)
            try Task.checkCancellation()
            try state.advance(job.id, to: .checking)
            phase = .checking
            let file = try await files.inspect(job, composition: render.makePlayerItem().asset)
            try Task.checkCancellation()
#if DEBUG
            try debugBeforePublication?()
#endif
            _ = try captureSource(job.snapshot, expected: job.sourceIdentity)
            try Task.checkCancellation()
            guard attempt == job.id else { throw CancellationError() }
            var candidate = state
            try candidate.complete(job.id, file: file)
            guard try files.availableBytes() >= 0 else { throw ExportIssue.capacity }
            guard let checked = candidate.jobs.first(where: { $0.id == job.id }) else { throw ExportIssue.result }
            try files.certify(checked)
            guard files.verified(checked) else { throw ExportIssue.result }
            try files.save(candidate)
            state = candidate
            published = true
#if DEBUG
            debugCompletedNativeDecodeRecovery = usedDecodeRecovery
#endif
        } catch {
#if DEBUG
            let native = error as NSError
            let underlying = native.userInfo[NSUnderlyingErrorKey] as? NSError
            debugFailureDiagnostic = "phase=\(String(describing:phase)) domain=\(native.domain) code=\(native.code) underlying=\(underlying.map { "\($0.domain) \($0.code)" } ?? "none")"
#endif
            let cancelled = Task.isCancelled || error is CancellationError
            let reason = cancelled ? cancellationReason : error.localizedDescription
            if let reason { issue = reason }
            do {
                try state.stop(job.id, cancelled: cancelled, reason: reason)
                try files.save(state)
            } catch {
                issue = error.localizedDescription
                stopBatch = true
            }
        }
    }

    private func releaseLane() {
        running = false
        previewDrain = nil
        let finished = onDrained
        onDrained = nil
        finished?()
    }

    private func finishGracePeriod() {
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
    }
}

struct BackgroundMoviePanel: View {
    @ObservedObject var queue: BackgroundMovieQueue
    let resumeStaged: () -> Bool
    let isCurrent: (BackgroundExportSnapshot) -> Bool

    var body: some View {
        ExportStudioView(queue: queue, resumeStaged:resumeStaged, isCurrent: isCurrent)
    }
}
