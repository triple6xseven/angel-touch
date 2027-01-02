// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Independent proposal state. The host editor owns the actual project and
/// its one undo transaction; no timeline writes occur here.
@MainActor
final class DirectorDraftSession: ObservableObject {
    @Published private(set) var snapshot: DirectorScanSnapshot?
    @Published private(set) var draft: DirectorDraft?
    @Published private(set) var mode: DirectorMode = .gamingHighlights
    @Published private(set) var budget: DirectorBudget = .seconds30
    @Published private(set) var revision = UUID()
    @Published private(set) var progress: MediaScanProgress?
    @Published private(set) var issue: String?
    @Published private(set) var scanCount = 0
    @Published private(set) var planCount = 0
    private var selection = DirectorSelection()
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var rebuildAfterDrain = false

    var isBusy: Bool { work != nil }
    var canApply: Bool {
        !isBusy && issue == nil && draft?.mode == mode && draft?.budget == budget &&
            draft?.selection == selection && draft?.shots.isEmpty == false
    }

    /// The caller explicitly requests analysis; switching policy, budget or
    /// user constraints only reads this same completed snapshot.
    func start(asset: MediaAsset, clip: Clip, options: DirectorScanOptions) {
        guard work == nil else { return }
        if let prior = snapshot, prior.options == options,
           let refreshed = DirectorEvidenceScan.replacingCaptions(in: prior, asset: asset, clip: clip) {
            if prior.asset != asset { draft = nil }
            snapshot = refreshed
            rebuild()
            return
        }
        let token = UUID()
        generation = token
        revision = UUID()
        issue = nil
        draft = nil
        snapshot = nil
        selection = DirectorSelection()
        progress = MediaScanProgress(title: "Reading local evidence")
        scanCount += 1
        work = Task {
            defer { finish(token) }
            do {
                let scan = try await DirectorEvidenceScan.scan(asset: asset, clip: clip, options: options) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.generation == token, self.work != nil,
                              value.timestamp >= (self.progress?.timestamp ?? 0) else { return }
                        self.progress = value
                    }
                }
                try Task.checkCancellation()
                guard generation == token else { return }
                snapshot = scan
                try await propose(scan, token: token)
            } catch is CancellationError {} catch {
                if generation == token && !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    func choose(mode: DirectorMode, budget: DirectorBudget) {
        guard self.mode != mode || self.budget != budget else { return }
        self.mode = mode
        self.budget = budget
        revision = UUID()
        if work != nil {
            // Scan completion reads the latest requested mode. If ranking is
            // already in flight, its revision is checked before publication.
            return
        }
        rebuild()
    }

    func cancel() {
        rebuildAfterDrain = false
        generation = UUID()
        revision = UUID()
        // Keep the worker slot until cancellation drains; do not allow a
        // new scan to overlap a native reader from the old request.
        work?.cancel()
        progress = nil
    }

    /// Called by the host when the selected asset or clip changes. A
    /// caption-only change keeps the decoded evidence; file/trim/clip changes
    /// discard it. No pending task may publish a previous caption plan.
    func reconcileSource(asset: MediaAsset, clip: Clip) {
        guard let prior = snapshot,
              let refreshed = DirectorEvidenceScan.replacingCaptions(in: prior, asset: asset, clip: clip)
        else { invalidateSource(); return }
        guard prior.asset != asset else { return }
        snapshot = refreshed
        draft = nil // old plan may cut into a newly supplied spoken interval
        revision = UUID()
        issue = nil
        if work != nil {
            cancel()
            rebuildAfterDrain = true
        } else {
            rebuild()
        }
    }

    func invalidateSource() {
        cancel()
        snapshot = nil
        draft = nil
        selection = DirectorSelection()
        issue = nil
    }

    func rebuild() {
        guard work == nil, let snapshot else { return }
        let token = UUID()
        generation = token
        revision = UUID()
        issue = nil
        progress = MediaScanProgress(title: "Planning from existing evidence")
        work = Task {
            defer { finish(token) }
            do { try await propose(snapshot, token: token) }
            catch is CancellationError {} catch {
                if generation == token && !Task.isCancelled { issue = error.localizedDescription }
            }
        }
    }

    func pin(_ range: DirectorRange, revision: UUID) {
        guard revision == self.revision, !isBusy,
              draft?.alternatives.contains(where: { $0.range == range }) == true else { return }
        if selection.pinned.contains(range) { selection.pinned.remove(range) }
        else { selection.pinned.insert(range) }
        rebuild()
    }

    func exclude(_ range: DirectorRange, revision: UUID) {
        guard revision == self.revision, !isBusy, !selection.pinned.contains(range),
              draft?.alternatives.contains(where: { $0.range == range }) == true else { return }
        selection.excluded.insert(range)
        rebuild()
    }

    func restore(_ range: DirectorRange, revision: UUID) {
        guard revision == self.revision, !isBusy, selection.excluded.contains(range) else { return }
        selection.excluded.remove(range)
        rebuild()
    }

    func replace(_ old: DirectorRange, with replacement: DirectorRange, revision: UUID) {
        guard revision == self.revision, !isBusy, let draft else { return }
        do {
            let replaced = try EditingDirector.replacing(old, with: replacement, in: draft)
            self.draft = replaced
            selection = replaced.selection
            self.revision = UUID()
            issue = nil
        } catch { issue = "This replacement cannot fit without changing another shot." }
    }

    func montage(project: Project, revision: UUID) throws -> Project {
        guard revision == self.revision, canApply, let snapshot, let draft,
              DirectorEvidenceScan.isCurrent(snapshot, project: project) else { throw DirectorError.staleSource }
        return try draft.montageProject(asset: snapshot.asset, original: snapshot.sourceClip,
                                        canvasWidth: project.canvasWidth, canvasHeight: project.canvasHeight)
    }

    private func propose(_ scan: DirectorScanSnapshot, token: UUID) async throws {
        // A mode change while planning requires a second computation, not a
        // second scan. Keep the active worker bounded to one.
        while generation == token {
            try Task.checkCancellation()
            let chosenMode = mode, chosenBudget = budget, chosenSelection = selection
            progress = MediaScanProgress(title: "Planning from existing evidence")
            planCount += 1
            let worker = Task.detached(priority: .userInitiated) {
                try EditingDirector.plan(evidence: scan.evidence, mode: chosenMode,
                                         budget: chosenBudget, selection: chosenSelection)
            }
            let value: DirectorDraft
            do {
                value = try await withTaskCancellationHandler(operation: {
                    try await worker.value
                }, onCancel: { worker.cancel() })
            } catch {
                try Task.checkCancellation()
                guard generation == token else { return }
                if chosenMode != mode || chosenBudget != budget || chosenSelection != selection { continue }
                throw error
            }
            try Task.checkCancellation()
            guard generation == token else { return }
            if chosenMode != mode || chosenBudget != budget || chosenSelection != selection { continue }
            draft = value
            revision = UUID()
            return
        }
    }

#if DEBUG
    func awaitCurrentWork() async {
        while let pending = work { await pending.value }
    }
#endif

    private func finish(_ token: UUID) {
        // No subsequent work is admitted until this task's defer.
        work = nil
        progress = nil
        if rebuildAfterDrain {
            rebuildAfterDrain = false
            rebuild()
        }
    }
}
