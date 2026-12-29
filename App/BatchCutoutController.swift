// SPDX-License-Identifier: MIT
import Foundation
import SwiftUI
import UIKit
import PhotosUI
import EditingCore

struct BatchCutoutRoots: Sendable {
    let jobs: URL
    let provider: URL
    let share: URL

    static func application() throws -> Self {
        let fm = FileManager.default
        var root = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                             appropriateFor: nil, create: true)
            .appendingPathComponent("AngelBatchCutoutV1", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else { throw BatchCutoutDiskIssue.unsafePath }
        var backup = URLResourceValues()
        backup.isExcludedFromBackup = true
        try root.setResourceValues(backup)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                             ofItemAtPath: root.path)
        return .init(jobs: root.appendingPathComponent("jobs", isDirectory: true),
                     provider: BatchCutoutProvider.temporaryRoot,
                     share: fm.temporaryDirectory.appendingPathComponent("angel-batch-share-v1", isDirectory: true))
    }
}

/// One controller for the app, not one per editor view. Dot A owns the
/// global media admission lane: host checks this controller's isBusy before
/// admitting other decoders and provides a live admission callback here.
/// Source handles are kept in memory only, and the worker slot is occupied
/// until the previous native worker actually returns after cancellation.
@MainActor
final class BatchCutoutController: ObservableObject {
    typealias Provider = @MainActor () async throws -> BatchCutoutProviderLease
    typealias Inspector = @Sendable (URL, UUID, UUID) throws -> BatchCutoutInputReceipt

    enum Phase: Equatable {
        case restoring, admitting, staging(Int, Int), rendering(Int, Int), sharing, clearing
        var title: String {
            switch self {
            case .restoring: return "Restoring batch"
            case .admitting: return "Preparing queue"
            case let .staging(index, total): return "Copying photo \(index)/\(total)"
            case let .rendering(index, total): return "Cutting out photo \(index)/\(total)"
            case .sharing: return "Verifying PNG files"
            case .clearing: return "Clearing batch"
            }
        }
        var queueWork: Bool {
            switch self {
            case .admitting, .staging, .rendering: return true
            default: return false
            }
        }
    }
    enum PauseReason: Equatable { case user, background, access, error }
    struct Share: Identifiable {
        let id = UUID()
        let lease: BatchCutoutShareLease
    }

    @Published private(set) var journal: BatchCutoutJournal?
    @Published private(set) var phase: Phase?
    @Published private(set) var pauseReason: PauseReason?
    @Published private(set) var notice: String?
    @Published private(set) var share: Share?
    @Published private(set) var sharePresented = false
    @Published private(set) var restored = false
    private let roots: BatchCutoutRoots
    private let verifier: BatchCutoutDiskVerifier
    private let renderer: BatchCutoutDiskStore.Renderer
    private let inspect: Inspector
    private let mayStartWork: @MainActor () -> Bool
    private var store: BatchCutoutDiskStore?
    private var providers: [UUID: Provider] = [:]
    private var liveLease: (UUID, BatchCutoutProviderLease)?
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var foreground = true
    private var resumeWhenForeground = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundGeneration = UUID()

    init(roots: BatchCutoutRoots, mayStartWork: @escaping @MainActor () -> Bool,
         verifier: BatchCutoutDiskVerifier = BatchCutoutImageVerifier.disk,
         renderer: @escaping BatchCutoutDiskStore.Renderer = BatchCutoutRenderer.worker,
         inspect: @escaping Inspector = { url, batch, item in
             try BatchCutoutImageVerifier.inspectInput(url, batchID: batch, itemID: item)
         }) {
        self.roots = roots
        self.mayStartWork = mayStartWork
        self.verifier = verifier
        self.renderer = renderer
        self.inspect = inspect
    }

    var isBusy: Bool { worker != nil }
    var readyCount: Int { journal?.readyIDs.count ?? 0 }
    var failures: Int { journal?.items.filter { $0.phase == .failed }.count ?? 0 }
    var finished: Bool { journal.map { $0.completedCount == $0.items.count } ?? false }
    var canStart: Bool { restored && journal == nil && !isBusy && share == nil && foreground }
    var canResume: Bool { restored && journal != nil && !finished && !isBusy && share == nil && foreground }
    var canShare: Bool { readyCount > 0 && !isBusy && share == nil && foreground }
    var canClear: Bool { journal != nil && !isBusy && share == nil && foreground }

    /// Run once on app startup, or retry after protected data becomes
    /// available. A restored unfinished job is explicitly paused: do not
    /// silently override a user pause from a former process.
    func restore() {
        guard !restored, worker == nil, foreground, mayStartWork() else { return }
        notice = nil; pauseReason = nil
        launch(.restoring) {
            let roots = self.roots
            let ids = try await Self.offMain {
                try BatchCutoutProviderLease.clearAbandoned(root: roots.provider)
                try BatchCutoutDiskStore.clearAbandonedShareLeases(root: roots.share)
                return try BatchCutoutDiskStore.discover(root: roots.jobs)
            }
            guard ids.count <= 1 else {
                self.notice = "More than one saved batch exists. No batch was modified."
                return
            }
            if let id = ids.first {
                let restoredStore = try await BatchCutoutDiskStore.open(root: roots.jobs, batchID: id, verifier: self.verifier)
                self.store = restoredStore
                self.journal = await restoredStore.snapshot()
                if !self.finished { self.pauseReason = .user }
                if self.failures > 0 { self.notice = "Some selected sources could not be restored. Ready files are still available." }
            }
            self.restored = true
        }
    }

    func submitPhotos(_ items: [PhotosPickerItem], options: BatchCutoutOptions) {
        submit(items.map { item in { try await BatchCutoutProvider.photo(item) } }, options: options)
    }
    func submitFiles(_ urls: [URL], options: BatchCutoutOptions) {
        let root = roots.provider
        submit(urls.map { url in { try await BatchCutoutProvider.file(url, root: root) } }, options: options)
    }

    /// Injectable provider closures keep tests independent of the Photos
    /// library. Invalid count is rejected before creating a job or copying.
    func submit(_ selected: [Provider], options: BatchCutoutOptions) {
        guard (1...BatchCutoutJournal.maximumItems).contains(selected.count), options.isValid else {
            notice = "Select between 1 and 50 photos."
            return
        }
        guard canStart, mayStartWork() else {
            notice = "Finish or clear the current operation before starting another batch."
            return
        }
        notice = nil; pauseReason = nil
        launch(.admitting) {
            let roots = self.roots, verifier = self.verifier, count = selected.count
            let newStore = try await Self.offMain {
                guard try BatchCutoutDiskStore.discover(root: roots.jobs).isEmpty else {
                    throw BatchCutoutDiskIssue.existingDirectory
                }
                return try BatchCutoutDiskStore.create(root: roots.jobs, count: count, options: options, verifier: verifier)
            }
            // If cancellation raced a durable create, adopt the saved job
            // and keep its live provider handles before checking cancellation.
            self.store = newStore
            let state = await newStore.snapshot()
            self.journal = state
            self.providers = Dictionary(uniqueKeysWithValues: zip(state.items.map(\.id), selected))
            try await self.runQueue(newStore)
        }
    }

    func pause() {
        guard phase?.queueWork == true else { return }
        pauseReason = .user
        resumeWhenForeground = false
        worker?.cancel()
    }

    func resume() {
        guard canResume, let store, mayStartWork() else {
            if journal != nil && !finished { notice = "Another media operation is active, or the previous task is still finishing." }
            return
        }
        notice = nil; pauseReason = nil; resumeWhenForeground = false
        launch(.admitting) { try await self.runQueue(store) }
    }

    /// Called by the host for actual scene lifecycle changes. Continue in
    /// Apple's finite background grace period when granted. At expiration
    /// cancel and checkpoint through the existing store; no indefinite iOS
    /// execution promise. Resume on foreground only after the worker drains.
    func sceneChanged(_ scene: ScenePhase) {
        switch scene {
        case .active:
            let wasBackground = !foreground
            foreground = true
            if wasBackground {
                endBackgroundTask()
                if phase?.queueWork == true, worker != nil, pauseReason == nil { beginBackgroundTask() }
            }
            if resumeWhenForeground && worker == nil { resume() }
            else if !restored && worker == nil { restore() }
        case .background:
            foreground = false
            guard let phase, phase.queueWork, worker != nil else { return }
            // The assertion must already have been acquired while active.
            // If unavailable, checkpoint rather than requesting it too late.
            if backgroundTask == .invalid { backgroundExpired(backgroundGeneration) }
        case .inactive: break
        @unknown default: break
        }
    }

    private func beginBackgroundTask() {
        guard foreground, backgroundTask == .invalid, worker != nil else { return }
        let token = UUID()
        backgroundGeneration = token
        // UIKit calls expiration synchronously on the main thread. Cancel
        // and end the assertion in that callback, without waiting for a
        // non-cooperative provider or Vision worker to drain.
        let identifier = UIApplication.shared.beginBackgroundTask(withName: "Angel Batch Cutout") { [weak self] in
            MainActor.assumeIsolated { self?.backgroundExpired(token) }
        }
        if backgroundGeneration == token { backgroundTask = identifier }
        else if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier) }
    }

    private func backgroundExpired(_ token: UUID) {
        guard token == backgroundGeneration else { return }
        // An older expiration must not override a manual pause, nor cancel a
        // new operation after the scene has already returned to foreground.
        if !foreground, phase?.queueWork == true, worker != nil, pauseReason != .user {
            pauseReason = .background
            resumeWhenForeground = true
            worker?.cancel()
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        backgroundGeneration = UUID()
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    func shareReady() {
        guard canShare, let store, let ids = journal?.readyIDs, mayStartWork() else { return }
        notice = nil
        launch(.sharing) {
            let lease = try await store.prepareShare(ids: ids, root: self.roots.share)
            self.journal = await store.snapshot()
            try Task.checkCancellation()
            self.sharePresented = false
            self.share = Share(lease: lease)
        }
    }

    func cancelSharePreparation() {
        guard phase == .sharing, share == nil else { return }
        worker?.cancel()
    }

    /// A prepared lease that never mounted may be recovered or cancelled.
    /// Once the real activity view appears, only its completion owns release.
    func markSharePresented(_ id: UUID) {
        guard share?.id == id else { return }
        sharePresented = true
    }

    func cancelPreparedShare() {
        guard share != nil, !sharePresented else { return }
        share = nil
    }

    /// Only call from UIActivityViewController's completion callback; not
    /// from a tile or popover's onDisappear.
    func shareCompleted(_ id: UUID, error: String? = nil) {
        guard share?.id == id else { return }
        share = nil // releasing lease removes only temporary shared PNG copies
        sharePresented = false
        if let error { notice = error }
    }

    /// Host must present explicit confirmation before this destructive action
    /// on the owned batch. No Photos/file-provider original is ever removed.
    func clearConfirmed() {
        guard canClear, let store, mayStartWork() else { return }
        notice = nil
        launch(.clearing) {
            try await store.discardOwnedBatch()
            self.store = nil; self.journal = nil; self.providers.removeAll(); self.liveLease = nil
            self.pauseReason = nil; self.resumeWhenForeground = false
        }
    }

    private func launch(_ initial: Phase, operation: @escaping @MainActor () async throws -> Void) {
        guard worker == nil else { return }
        let token = UUID()
        generation = token
        phase = initial
        worker = Task {
            defer { finish(token) }
            do { try await operation() }
            catch is CancellationError {
                if phase?.queueWork == true, pauseReason == nil { pauseReason = .user }
            } catch {
                if let store { journal = await store.snapshot() }
                if Self.accessUnavailable(error) {
                    pauseReason = .access
                    notice = "Protected files or storage are unavailable. Resume when access returns."
                } else {
                    pauseReason = .error
                    notice = error.localizedDescription
                }
            }
        }
        if initial.queueWork { beginBackgroundTask() }
    }

    private func finish(_ token: UUID) {
        guard generation == token else { return }
        worker = nil
        phase = nil
        endBackgroundTask()
        if finished { pauseReason = nil; resumeWhenForeground = false }
        if resumeWhenForeground && foreground && !finished && pauseReason == .background { resume() }
    }

    private func runQueue(_ store: BatchCutoutDiskStore) async throws {
        // Only on explicit resume/live recovery, not after every item.
        try await store.reconcileLive(preservingAwaiting: Set(providers.keys))
        var state = await store.snapshot()
        journal = state
        let stillAwaiting = Set(state.items.filter { $0.phase == .awaitingSource }.map(\.id))
        providers = providers.filter { stillAwaiting.contains($0.key) }
        if let liveLease, !stillAwaiting.contains(liveLease.0) { self.liveLease = nil }
        // Stage every selected representation before beginning expensive
        // inference. Existing staged inputs never reload their providers.
        for (index, item) in state.items.enumerated() where item.phase == .awaitingSource {
            try Task.checkCancellation()
            phase = .staging(index + 1, state.items.count)
            try await stage(item, batch: state.id, store: store)
            journal = await store.snapshot()
        }
        state = await store.snapshot()
        journal = state
        for (index, item) in state.items.enumerated() where item.phase == .staged {
            try Task.checkCancellation()
            phase = .rendering(index + 1, state.items.count)
            do {
                _ = try await store.render(item.id, using: renderer)
            } catch {
                if error is CancellationError || Task.isCancelled || Self.accessUnavailable(error) { throw error }
                // A write may have published the verified directory while
                // the journal still needs recovery. Do not repeat Vision.
                let current = await store.snapshot()
                if error as? BatchCutoutDiskIssue == .quotaExceeded,
                   current.items.first(where: { $0.id == item.id })?.phase == .staged {
                    try await store.recordOutputLimit(item.id)
                    notice = "The batch output limit is reached. Ready PNGs can still be shared."
                } else if current.items.first(where: { $0.id == item.id })?.failure == .outputLimit {
                    notice = "A PNG exceeded the output limit. Ready PNGs can still be shared."
                } else if current.items.first(where: { $0.id == item.id })?.phase != .failed {
                    try await store.reconcileLive(preservingAwaiting: Set(providers.keys))
                    let recovered = await store.snapshot()
                    guard let resolved = recovered.items.first(where: { $0.id == item.id }),
                          resolved.phase == .ready || resolved.phase == .failed else { throw error }
                }
            }
            journal = await store.snapshot()
        }
        try Task.checkCancellation()
        providers.removeAll(); liveLease = nil
        journal = await store.snapshot()
        pauseReason = nil
    }

    private func stage(_ item: BatchCutoutJournal.Item, batch: UUID, store: BatchCutoutDiskStore) async throws {
        let id = item.id
        do {
            let lease: BatchCutoutProviderLease
            if let pending = liveLease, pending.0 == id { lease = pending.1 }
            else {
                guard let provider = providers[id] else { throw BatchCutoutRenderFailure(.providerUnavailable) }
                do { lease = try await provider() }
                catch {
                    if error is CancellationError || Task.isCancelled || Self.accessUnavailable(error) { throw error }
                    if error is BatchCutoutProviderIssue || error is BatchCutoutDiskIssue { throw error }
                    throw BatchCutoutRenderFailure(.providerUnavailable)
                }
                liveLease = (id, lease)
            }
            try Task.checkCancellation()
            let inspector = inspect, url = lease.url
            let receipt = try await Self.offMain { try inspector(url, batch, id) }
            try Task.checkCancellation()
            try await store.stage(source: url, receipt: receipt)
        } catch {
            if error is CancellationError || Task.isCancelled || Self.accessUnavailable(error) { throw error }
            let reason: BatchCutoutJournal.Failure
            if let failure = error as? BatchCutoutRenderFailure { reason = failure.reason }
            else if error is BatchCutoutProviderIssue || error is BatchCutoutImageVerifier.Failure { reason = .unsupportedSource }
            else if let disk = error as? BatchCutoutDiskIssue {
                // Source can be unsupported or over budget, while a valid
                // rename orphan must be adopted before declaring failure.
                reason = disk == .quotaExceeded ? .unsupportedSource : .writeFailed
            } else {
                // A Foundation write failure can prevent the journal from
                // updating; try live recovery. Keep the provider if no
                // durable resolution is possible, and let the user resume.
                try await store.reconcileLive(preservingAwaiting: Set(providers.keys))
                let state = await store.snapshot()
                guard state.items.first(where: { $0.id == id })?.phase == .staged else { throw error }
                providers.removeValue(forKey: id); liveLease = nil
                return
            }
            let admittedReason: BatchCutoutJournal.Failure =
                [.providerUnavailable, .unsupportedSource, .writeFailed].contains(reason) ? reason : .unsupportedSource
            _ = try await store.recordProviderFailure(id, reason: admittedReason)
        }
        providers.removeValue(forKey: id)
        liveLease = nil
    }

    private nonisolated static func offMain<T: Sendable>(_ action: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { try action() }
        return try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: { task.cancel() })
    }

    private nonisolated static func accessUnavailable(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == NSCocoaErrorDomain && (e.code == NSFileReadNoPermissionError || e.code == NSFileWriteNoPermissionError)) ||
            (e.domain == NSPOSIXErrorDomain && (e.code == 1 || e.code == 13))
    }

#if DEBUG
    func awaitCurrentWork() async {
        while let current = worker { await current.value }
    }
#endif
}
