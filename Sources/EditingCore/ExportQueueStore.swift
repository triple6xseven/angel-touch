// SPDX-License-Identifier: MIT
import Foundation

/// A serial state machine. Only the adapter creates files, and it commits an
/// updated archive before granting the worker a claim or publishing a result.
public struct ExportQueueStore: Sendable {
    public static let outputLimit: Int64 = 2 * 1_024 * 1_024 * 1_024
    public static let archiveLimit = 4 * 1_024 * 1_024
    public private(set) var jobs: [ExportJob] = []
    public private(set) var presets: [ExportPreset] = []
    public var paused = false
    public init() {}

    public mutating func save(_ preset: ExportPreset) throws {
        guard presets.count < 16 else { throw ExportIssue.presetLimit }
        guard !(presets + ExportPreset.standard).contains(where: {
            $0.name.caseInsensitiveCompare(preset.name) == .orderedSame
        }) else { throw ExportIssue.name }
        presets.append(preset)
    }

    public mutating func forget(_ preset: ExportPreset) {
        presets.removeAll { $0 == preset }
    }

    public mutating func enqueue(_ snapshot: BackgroundExportSnapshot, title: String, sourceIdentity: Data,
                                 presets: [ExportPreset],
                                 availableBytes: Int64,
                                 range: Range<Int64>? = nil, reservingSlots: Int = 0) throws {
        guard range == nil else { throw ExportIssue.range }
        guard sourceIdentity.count == 32 else { throw ExportIssue.source }
        guard !presets.isEmpty, presets.count <= 6 else { throw ExportIssue.queueFull }
        guard !title.isEmpty, title.utf8.count <= 512 else { throw ExportIssue.name }
        let batch = presets.map { ExportJob(snapshot: snapshot, title: title, sourceIdentity: sourceIdentity, preset: $0) }
        try admit(jobs + batch, availableBytes: availableBytes, reservingSlots: reservingSlots)
    }

    /// A retry staged from history must be able to launch through the editor's
    /// existing submit action even if there is only disk space for one copy.
    /// Consume each exact retry at most once. A fresh snapshot ID is expected.
    /// Ordinary explicit submissions and variants are never collapsed.
    public mutating func submit(_ snapshot: BackgroundExportSnapshot, title: String, sourceIdentity: Data,
                                presets: [ExportPreset], availableBytes: Int64) throws {
        guard !paused else { throw ExportIssue.paused }
        guard !presets.isEmpty, presets.count <= 6 else { throw ExportIssue.queueFull }
        var remaining = presets
        for job in jobs where job.status == .retrying && job.sourceIdentity == sourceIdentity &&
            job.snapshot.captionStyle == snapshot.captionStyle &&
            job.snapshot.matches(projectKey: snapshot.projectKey, project: snapshot.project, sequenceID: snapshot.sequenceID) {
            if let index = remaining.firstIndex(of: job.preset) { remaining.remove(at: index) }
        }
        if remaining.isEmpty {
            try checkCapacity(availableBytes)
        } else {
            try enqueue(snapshot, title: title, sourceIdentity: sourceIdentity,
                        presets: remaining, availableBytes: availableBytes)
        }
    }

    public mutating func retry(_ id: UUID, availableBytes: Int64, reservingSlots: Int = 0) throws {
        guard let job = jobs.first(where: { $0.id == id }), job.status.retryable else { throw ExportIssue.state }
        let next = ExportJob(snapshot: job.snapshot, title: job.title, sourceIdentity: job.sourceIdentity,
                             preset: job.preset, retry: true)
        try admit(jobs.filter { $0.id != id } + [next], availableBytes: availableBytes, reservingSlots: reservingSlots)
    }

    /// Reserving one or more slots lets a host that acquires its render
    /// lease via a new submission still launch every staged attempt.
    public var freeSlots: Int {
        let pending = jobs.filter { $0.status.queued || $0.status.active }.count
        return max(0, min(6 - pending, 12 - jobs.count))
    }

    private mutating func admit(_ candidate: [ExportJob], availableBytes: Int64, reservingSlots: Int) throws {
        var next = self
        next.jobs = candidate
        try next.checkCapacity(availableBytes)
        guard (0...next.freeSlots).contains(reservingSlots) else { throw ExportIssue.launch }
        for job in candidate where job.status.queued { _ = try job.renderProject() }
        self = next
    }

    /// The caller passes the smaller of free space after a device safety
    /// margin and remaining capacity of the private movie directory.
    public func checkCapacity(_ availableBytes: Int64) throws {
        let pending = jobs.filter { $0.status.queued || $0.status.active }
        guard jobs.count <= 12, pending.count <= 6 else { throw ExportIssue.queueFull }
        let retained = jobs.compactMap { $0.result?.bytes }.reduce(Int64.zero, +)
        let required = pending.map(\.reservation).reduce(Int64.zero, +)
        guard required <= min(availableBytes, Self.outputLimit - retained) else { throw ExportIssue.capacity }
    }

    /// The caller supplies both neighbours in their displayed order. A late
    /// action cannot reverse a previous move or affect a newly claimed job.
    public mutating func swapWaiting(earlier: UUID, later: UUID) throws {
        guard let first = jobs.firstIndex(where: { $0.id == earlier && $0.status.queued }),
              let second = jobs.indices.dropFirst(first + 1).first(where: { jobs[$0].status.queued }),
              jobs[second].id == later else { throw ExportIssue.state }
        jobs.swapAt(first, second)
    }

    public mutating func beginNext() -> ExportJob? {
        guard !paused, !jobs.contains(where: { $0.status.active }),
              let i = jobs.firstIndex(where: { $0.status.queued }) else { return nil }
        jobs[i].status = .preparing
        return jobs[i]
    }

    public mutating func advance(_ id: UUID, to next: ExportJob.Status) throws {
        guard let i = jobs.firstIndex(where: { $0.id == id }),
              (jobs[i].status == .preparing && next == .rendering) ||
              (jobs[i].status == .rendering && next == .checking) else { throw ExportIssue.state }
        jobs[i].status = next
    }

    public mutating func complete(_ id: UUID, file: ExportFileInfo) throws {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status == .checking
        else { throw ExportIssue.state }
        try jobs[i].validate(file)
        let retained = jobs.compactMap { $0.result?.bytes }.reduce(Int64.zero, +)
        guard file.bytes <= Self.outputLimit - retained else { throw ExportIssue.capacity }
        jobs[i].result = file
        jobs[i].completed = Date()
        jobs[i].status = .completed
    }

    public mutating func stop(_ id: UUID, cancelled: Bool, reason: String?) throws {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].status.active
        else { throw ExportIssue.state }
        jobs[i].status = cancelled ? .cancelled : .failed
        jobs[i].message = reason.map { String(decoding: $0.utf8.prefix(960), as: UTF8.self) }
    }

    /// A lost host lease must never launch backlog on a later, unrelated
    /// export. Keep the immutable snapshots available for explicit retries.
    public mutating func interruptWaiting() {
        paused = true
        for i in jobs.indices where jobs[i].status.queued {
            jobs[i].status = .interrupted
            jobs[i].message = "The batch stopped. Queue a retry to include this snapshot again."
        }
    }

    public mutating func remove(_ id: UUID) throws {
        guard let i = jobs.firstIndex(where: { $0.id == id }), !jobs[i].status.active
        else { throw ExportIssue.state }
        jobs.remove(at: i)
    }

    public mutating func refresh(_ verified: (ExportJob) -> Bool) {
        for i in jobs.indices where jobs[i].status == .completed && !verified(jobs[i]) {
            jobs[i].status = .interrupted
            jobs[i].result = nil
            jobs[i].completed = nil
            jobs[i].message = ExportIssue.result.localizedDescription
        }
    }

    private struct Archive: Codable {
        let version: Int
        let paused: Bool
        let presets: [ExportPreset]
        let jobs: [ExportJob]
    }

    public func archive() throws -> Data {
        let data = try JSONEncoder().encode(Archive(version: 1, paused: paused, presets: presets, jobs: jobs))
        // Leave room for status, terminal metadata and a bounded error,
        // even at the journal limit. A valid admission can still be stopped.
        let pending = jobs.filter { $0.status.queued || $0.status.active }.count
        guard data.count <= Self.archiveLimit - pending * 8_192 else { throw ExportIssue.archive }
        return data
    }

    public static func restore(_ data: Data, interrupted: (ExportJob) -> Void = { _ in },
                               verified: (ExportJob) -> Bool) throws -> Self {
        guard data.count <= archiveLimit else { throw ExportIssue.archive }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        guard archive.version == 1, archive.jobs.count <= 12,
              Set(archive.jobs.map(\.id)).count == archive.jobs.count,
              archive.jobs.filter({ $0.status.active }).count <= 1,
              archive.jobs.filter({ $0.status.active || $0.status.queued }).count <= 6 else { throw ExportIssue.archive }
        var state = Self()
        state.paused = archive.paused
        for preset in archive.presets { try state.save(preset) }
        for var job in archive.jobs {
            guard job.sourceIdentity.count == 32, !job.title.isEmpty, job.title.utf8.count <= 512,
                  (job.message?.utf8.count ?? 0) <= 963,
                  (job.status == .completed) == (job.result != nil),
                  (job.status == .completed) == (job.completed != nil) else { throw ExportIssue.archive }
            _ = try job.renderProject()
            if let file = job.result { try job.validate(file) }
            if job.status.queued || job.status.active {
                job.status = .interrupted
                job.message = "The app stopped. Retry to use the captured timeline."
            }
            state.jobs.append(job)
        }
        state.refresh(verified)
        try state.checkCapacity(.max)
        // Report only an unfinished attempt recorded in the verified journal.
        // Never feed a stale completed output to staging cleanup.
        for job in archive.jobs where job.status.queued || job.status.active ||
            job.status == .cancelled || job.status == .failed {
            interrupted(job)
        }
        return state
    }
}
