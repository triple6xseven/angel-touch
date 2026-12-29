// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Host integration contract. Capture the host workspace epoch when this
/// request is received. Before committing after any suspension, check the
/// same epoch and call session.validateRhythmRequest with the live project.
/// The candidate is the exact reviewed montage, not a regenerated plan.
struct DirectorRhythmHostRequest: Sendable {
    let review: DirectorRhythmReview
    let candidate: Project
    let videoKey: EvidenceCache.Key
    let soundtrackKey: EvidenceCache.Key
}

/// Independent proposal state. The host editor owns the actual project and
/// its one undo transaction; no timeline writes occur here.
@MainActor
final class DirectorDraftSession: ObservableObject {
    @Published private(set) var snapshot: DirectorScanSnapshot?
    @Published private(set) var draft: DirectorDraft?
    @Published private(set) var speechCaptionDraft: DirectorSpeechCaptionDraft?
    @Published private(set) var mode: DirectorMode = .gamingHighlights
    @Published private(set) var budget: DirectorBudget = .seconds30
    @Published private(set) var pacing: DirectorPacing = .balanced
    @Published private(set) var revision = UUID()
    @Published private(set) var progress: MediaScanProgress?
    @Published private(set) var issue: String?
    @Published private(set) var speechNotice: String?
    @Published private(set) var rhythmReview: DirectorRhythmReview?
    @Published private(set) var soundtrackSnapshot: DirectorSoundtrackSnapshot?
    @Published private(set) var soundtrackScanCount = 0
    @Published private(set) var rhythmNotice: String?
    @Published private(set) var rhythmPriorityConfirmed = false
    private var rhythmProposal: DirectorRhythmProposal?
    private var rhythmBaselineRevision: UUID?
    private var rhythmWorkActive = false
    @Published private(set) var scanCount = 0
    @Published private(set) var planCount = 0
    private var selection = DirectorSelection()
    private var draftPacing: DirectorPacing?
    private var work: Task<Void, Never>?
    private var generation = UUID()
    private var rebuildAfterDrain = false
    private var pendingCaptionBinding: DirectorSpeechCaptionBinding?

    var isBusy: Bool { work != nil }
    var mayStartWork: @MainActor () -> Bool = { true }
    private var draftMatchesCurrentChoice: Bool {
        draftPacing == pacing && draft?.mode == mode && draft?.budget == budget &&
            draft?.selection == selection
    }
    var canApply: Bool {
        !isBusy && issue == nil && draftMatchesCurrentChoice && draft?.shots.isEmpty == false
    }

    /// The caller explicitly requests analysis; switching policy, budget or
    /// user constraints only reads this same completed snapshot.
    func start(asset: MediaAsset, clip: Clip, options: DirectorScanOptions) {
        guard work == nil else { return }
        guard mayStartWork() else { issue = "Finish or pause the current media job first."; return }
        discardRhythmReview()
        if let prior = snapshot, prior.options == options,
           let refreshed = DirectorEvidenceScan.replacingCaptions(in: prior, asset: asset, clip: clip, confirmedBinding: pendingCaptionBinding) {
            if prior.asset != asset { draft = nil; draftPacing = nil; speechCaptionDraft = nil; pendingCaptionBinding = nil }
            snapshot = refreshed
            rebuild()
            return
        }
        let token = UUID()
        generation = token
        revision = UUID()
        issue = nil
        speechNotice = nil
        draft = nil
        draftPacing = nil
        speechCaptionDraft = nil
        pendingCaptionBinding = nil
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

    /// One explicit local Speech job, admitted in the same worker slot as
    /// the video scan/planner. Cancellation and source changes invalidate
    /// its generation before publishing anything. A failed request retains
    /// the prior reviewed draft and its stored-caption fallback.
    var canRecognizeSpeech: Bool {
        guard !isBusy, let snapshot else { return false }
        return snapshot.asset.captionCues == nil &&
            snapshot.evidence.scope.range.duration <= DirectorSpeechEvidence.maximumCaptureTicks
    }

    func recognizeSpeech(asset: MediaAsset, clip: Clip, localeIdentifier: String) {
        guard canRecognizeSpeech, let prior = snapshot,
              prior.asset == asset, prior.sourceClip == clip else { return }
        guard mayStartWork() else { speechNotice = "Finish or pause the current media job first."; return }
        discardRhythmReview()
        let token = UUID()
        generation = token
        revision = UUID()
        issue = nil
        speechNotice = nil
        pendingCaptionBinding = nil
        progress = MediaScanProgress(title: "Recognizing speech on device")
        let previousDraft = draft
        work = Task {
            defer { finish(token) }
            var recognized: DirectorScanSnapshot?
            do {
                let refreshed = try await DirectorEvidenceScan.recognizingSpeech(in: prior,
                    asset: asset, clip: clip, localeIdentifier: localeIdentifier)
                try Task.checkCancellation()
                guard generation == token else { return }
                recognized = refreshed
                // Plan using the new evidence before exposing its revision.
                try await propose(refreshed, token: token)
            } catch is CancellationError {} catch {
                if generation == token && !Task.isCancelled {
                    draft = previousDraft
                    if let recognized {
                        // New evidence succeeded, but the existing pins may
                        // now cut into speech. Retain it for an explicit
                        // unpin/rebuild without repeating recognition; block
                        // old draft Apply until the new plan is valid.
                        snapshot = recognized
                        speechCaptionDraft = recognized.evidence.rawSpeech.flatMap {
                            DirectorSpeechCaptionDraft(evidence: $0, asset: recognized.asset, clip: recognized.sourceClip)
                        }
                        issue = "Speech was recognized but the draft needs review: " + error.localizedDescription
                    } else {
                        snapshot = prior
                        speechNotice = error.localizedDescription
                    }
                }
            }
        }
    }

    /// The host admits this explicit operation in its global media worker
    /// lane. Source evidence and its proposed placement are separate.
    func reviewRhythm(project: Project, soundtrack: Clip, asset: MediaAsset,
                      placement: Int64, pacing: DirectorPacing, allowScan: Bool,
                      mayStartWork: () -> Bool) {
        guard work == nil, self.mayStartWork(), mayStartWork() else {
            rhythmNotice = "Another media operation is active. Try again when it finishes."
            return
        }
        guard canApply, pacing == self.pacing, let baseline = draft, let scan = snapshot,
              DirectorEvidenceScan.isCurrent(scan, project: project),
              project.clips.contains(soundtrack), project.assets.contains(asset),
              DirectorSoundtrackScope(asset: asset, clip: soundtrack) != nil,
              placement >= 0, placement < baseline.budget.ticks,
              let origin = project.clips.compactMap({ $0.timeMap?.timelineEnd }).max() else {
            rhythmNotice = "The video, soundtrack, or placement is no longer current."
            return
        }
        let cached = soundtrackSnapshot.flatMap {
            DirectorSoundtrackScan.current($0, asset: asset, clip: soundtrack) ? $0 : nil
        }
        guard cached != nil || allowScan else {
            rhythmNotice = "Analyze the selected soundtrack first."
            return
        }
        let token = UUID(), baselineRevision = revision
        generation = token
        rhythmReview = nil
        rhythmProposal = nil
        rhythmBaselineRevision = nil
        rhythmNotice = nil
        rhythmPriorityConfirmed = false
        rhythmWorkActive = true
        progress = MediaScanProgress(title: cached == nil ? "Reading local soundtrack" : "Aligning with observed beats")
        work = Task {
            defer { rhythmWorkActive = false; finish(token) }
            do {
                let sound: DirectorSoundtrackSnapshot
                if let cached { sound = cached }
                else {
                    soundtrackScanCount += 1
                    sound = try await DirectorSoundtrackScan.scan(asset: asset, clip: soundtrack) { [weak self] value in
                        Task { @MainActor in
                            guard let self, self.generation == token, self.rhythmWorkActive,
                                  value.timestamp >= (self.progress?.timestamp ?? 0) else { return }
                            self.progress = value
                        }
                    }
                }
                try Task.checkCancellation()
                guard generation == token, revision == baselineRevision else { return }
                soundtrackSnapshot = sound
                guard let projection = DirectorSoundtrackScan.project(sound, asset: asset, clip: soundtrack,
                        draftPlacementTicks: placement, appendOriginTicks: origin) else {
                    throw DirectorSoundtrackScanIssue.changed
                }
                progress = MediaScanProgress(title: "Aligning with observed beats")
                let worker = Task.detached(priority: .userInitiated) {
                    let proposal = try DirectorRhythmPlanner.refine(baseline: baseline,
                        evidence: scan.evidence, soundtrack: projection, pacing: pacing)
                    let review = try DirectorRhythmReview(revision: UUID(), base: project, proposal: proposal,
                        choice: .prioritizeDuration, video: scan.sourceClip, videoAsset: scan.asset,
                        soundtrack: soundtrack, soundtrackAsset: asset)
                    return (proposal, review)
                }
                let (proposal, review) = try await withTaskCancellationHandler(operation: {
                    try await worker.value
                }, onCancel: { worker.cancel() })
                try Task.checkCancellation()
                guard generation == token, revision == baselineRevision,
                      DirectorEvidenceScan.isCurrent(scan, project: project),
                      DirectorSoundtrackScan.current(sound, asset: asset, clip: soundtrack) else { return }
                rhythmProposal = proposal
                rhythmBaselineRevision = baselineRevision
                rhythmPriorityConfirmed = proposal.status != .durationTradeoff
                rhythmReview = review
            } catch is CancellationError {} catch {
                if generation == token && revision == baselineRevision && !Task.isCancelled {
                    rhythmNotice = error.localizedDescription
                }
            }
        }
    }

    var hasShorterRhythmOption: Bool { rhythmProposal?.status == .durationTradeoff }

    func chooseRhythm(_ choice: DirectorRhythmReviewChoice, project: Project, reviewRevision: UUID) {
        guard !isBusy, let prior = rhythmReview, prior.revision == reviewRevision,
              prior.base == project, rhythmBaselineRevision == revision, let proposal = rhythmProposal,
              let scan = snapshot, let sound = soundtrackSnapshot,
              DirectorEvidenceScan.isCurrent(scan, project: project),
              let clip = project.clips.first(where: { $0.id == sound.sourceClip.id }),
              DirectorSoundtrackScan.current(sound, asset: sound.asset, clip: clip) else { return }
        if choice == prior.choice {
            rhythmPriorityConfirmed = true
            return
        }
        do {
            rhythmReview = try DirectorRhythmReview(revision: UUID(), base: project, proposal: proposal,
                choice: choice, video: scan.sourceClip, videoAsset: scan.asset,
                soundtrack: clip, soundtrackAsset: sound.asset)
            rhythmPriorityConfirmed = true
            rhythmNotice = nil
        } catch { rhythmNotice = error.localizedDescription }
    }

    /// Resolve a command against the exact displayed review before passing
    /// the baseline revision to Pin/Replace/Exclude. This also admits
    /// display-only overhang plans, but never a stale menu or source seek.
    func rhythmControlRevision(project: Project, reviewRevision: UUID) -> UUID? {
        guard !isBusy, let review = rhythmReview, review.revision == reviewRevision,
              review.base == project, rhythmBaselineRevision == revision,
              let scan = snapshot, let sound = soundtrackSnapshot,
              let clip = project.clips.first(where: { $0.id == sound.sourceClip.id }),
              DirectorEvidenceScan.isCurrent(scan, project: project),
              DirectorSoundtrackScan.current(sound, asset: sound.asset, clip: clip) else { return nil }
        return revision
    }

    /// The host checks its workspace epoch and exact live project before its
    /// single Undo transaction. The exact previously reviewed IDs are reused.
    func rhythmCandidate(project: Project, reviewRevision: UUID) throws -> Project {
        guard !isBusy, rhythmPriorityConfirmed, let review = rhythmReview, rhythmBaselineRevision == revision,
              let scan = snapshot, let sound = soundtrackSnapshot,
              let clip = project.clips.first(where: { $0.id == sound.sourceClip.id }),
              DirectorEvidenceScan.isCurrent(scan, project: project),
              DirectorSoundtrackScan.current(sound, asset: sound.asset, clip: clip) else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        return try review.applying(to: project, revision: reviewRevision)
    }

    func rhythmHostRequest(project: Project, reviewRevision: UUID) throws -> DirectorRhythmHostRequest {
        let candidate = try rhythmCandidate(project: project, reviewRevision: reviewRevision)
        guard let review = rhythmReview, let scan = snapshot, let sound = soundtrackSnapshot else {
            throw DirectorRhythmMontageIssue.staleSource
        }
        return DirectorRhythmHostRequest(review: review, candidate: candidate,
            videoKey: scan.sourceKey, soundtrackKey: sound.sourceKey)
    }

    func validateRhythmRequest(_ request: DirectorRhythmHostRequest, liveProject: Project) throws {
        let current = try rhythmHostRequest(project: liveProject, reviewRevision: request.review.revision)
        guard current.review == request.review, current.candidate == request.candidate,
              current.videoKey == request.videoKey, current.soundtrackKey == request.soundtrackKey else {
            throw DirectorRhythmMontageIssue.staleSource
        }
    }

    func discardRhythmReview() {
        rhythmReview = nil
        rhythmProposal = nil
        rhythmBaselineRevision = nil
        rhythmNotice = nil
        rhythmPriorityConfirmed = false
        if rhythmWorkActive { cancel() }
    }

    func choosePacing(_ value: DirectorPacing) {
        guard !isBusy, pacing != value else { return }
        pacing = value
        discardRhythmReview()
        revision = UUID()
        rebuild()
    }

    func choose(mode: DirectorMode, budget: DirectorBudget) {
        guard self.mode != mode || self.budget != budget else { return }
        let wasRhythmWorking = rhythmWorkActive
        discardRhythmReview()
        self.mode = mode
        self.budget = budget
        revision = UUID()
        if work != nil {
            if wasRhythmWorking { rebuildAfterDrain = true }
            // Scan completion reads the latest requested mode. If ranking is
            // already in flight, its revision is checked before publication.
            return
        }
        rebuild()
    }

    func cancel() {
        rebuildAfterDrain = false
        rhythmReview = nil
        rhythmProposal = nil
        rhythmBaselineRevision = nil
        rhythmPriorityConfirmed = false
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
              let refreshed = DirectorEvidenceScan.replacingCaptions(in: prior, asset: asset, clip: clip, confirmedBinding: pendingCaptionBinding)
        else { invalidateSource(); return }
        guard prior.asset != asset else { return }
        discardRhythmReview()
        snapshot = refreshed
        speechCaptionDraft = nil
        pendingCaptionBinding = nil
        speechNotice = nil
        draft = nil // old plan may cut into a newly supplied spoken interval
        draftPacing = nil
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
        discardRhythmReview()
        cancel()
        snapshot = nil
        draft = nil
        draftPacing = nil
        speechCaptionDraft = nil
        pendingCaptionBinding = nil
        speechNotice = nil
        selection = DirectorSelection()
        issue = nil
    }

    func rebuild() {
        guard work == nil, let snapshot else { return }
        discardRhythmReview()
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
        guard revision == self.revision, !isBusy, draftMatchesCurrentChoice,
              draft?.alternatives.contains(where: { $0.range == range }) == true else { return }
        if selection.pinned.contains(range) { selection.pinned.remove(range) }
        else { selection.pinned.insert(range) }
        rebuild()
    }

    func exclude(_ range: DirectorRange, revision: UUID) {
        guard revision == self.revision, !isBusy, draftMatchesCurrentChoice, !selection.pinned.contains(range),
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
        guard revision == self.revision, !isBusy, draftMatchesCurrentChoice, let draft else { return }
        do {
            let replaced = try EditingDirector.replacing(old, with: replacement, in: draft)
            discardRhythmReview()
            self.draft = replaced
            selection = replaced.selection
            self.revision = UUID()
            issue = nil
        } catch { issue = "This replacement cannot fit without changing another shot." }
    }

    func editSpeechCaption(cueID: UUID, text: String, revision: UUID) throws {
        guard revision == self.revision, !isBusy, var review = speechCaptionDraft else { throw DirectorError.staleSource }
        try review.replaceText(cueID: cueID, with: text)
        speechCaptionDraft = review
    }

    /// Separate explicit host transaction, not a side effect of planning.
    /// A selection/asset/file or revision change refuses the old proposal.
    func captionProject(project: Project, revision: UUID, edits: [UUID: String] = [:]) throws -> Project {
        guard revision == self.revision, !isBusy, let snapshot, var review = speechCaptionDraft,
              DirectorEvidenceScan.isCurrent(snapshot, project: project) else { throw DirectorError.staleSource }
        for (id, text) in edits { try review.replaceText(cueID: id, with: text) }
        let candidate = try review.applying(to: project)
        pendingCaptionBinding = review.confirmedBinding(in: candidate)
        return candidate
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
            let chosenMode = mode, chosenBudget = budget, chosenSelection = selection, chosenPacing = pacing
            progress = MediaScanProgress(title: "Planning from existing evidence")
            planCount += 1
            let worker = Task.detached(priority: .userInitiated) {
                let plan = try EditingDirector.plan(evidence: scan.evidence, mode: chosenMode,
                                         budget: chosenBudget, selection: chosenSelection, pacing: chosenPacing)
                let captions = scan.evidence.rawSpeech.flatMap {
                    DirectorSpeechCaptionDraft(evidence: $0, asset: scan.asset, clip: scan.sourceClip)
                }
                return (plan, captions)
            }
            let value: DirectorDraft
            let captions: DirectorSpeechCaptionDraft?
            do {
                (value, captions) = try await withTaskCancellationHandler(operation: {
                    try await worker.value
                }, onCancel: { worker.cancel() })
            } catch {
                try Task.checkCancellation()
                guard generation == token else { return }
                if chosenMode != mode || chosenBudget != budget || chosenSelection != selection || chosenPacing != pacing { continue }
                throw error
            }
            try Task.checkCancellation()
            guard generation == token else { return }
            if chosenMode != mode || chosenBudget != budget || chosenSelection != selection || chosenPacing != pacing { continue }
            // Publish the exact evidence and its draft together, including
            // when a Speech job was canceled before it could publish.
            if snapshot?.evidence.rawSpeech != scan.evidence.rawSpeech || snapshot?.asset != scan.asset {
                speechCaptionDraft = captions
            }
            snapshot = scan
            draftPacing = chosenPacing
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
