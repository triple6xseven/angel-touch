// SPDX-License-Identifier: MIT
import Foundation

/// A short-lived projection of work the window already owns. There is one
/// slot per route. Neither the work nor the user's media is persisted here.
public struct ActivityDockFeed: Sendable, Equatable {
    public enum Slot: String, Sendable, CaseIterable {
        case exports, crops, scan, prepared, moments, captions, border, scanNotice, notice
    }
    public enum Phase: Int, Sendable {
        case warning, working, paused, ready, info
    }
    public struct ID: Hashable, Sendable {
        public let slot: Slot
        public let token: String
        public init(slot: Slot, token: String) {
            self.slot = slot
            self.token = token
        }
    }

    /// Indeterminate operations supply no counter. A denominator of zero,
    /// partial updates and impossible values never appear as a percentage.
    public struct Count: Sendable, Equatable {
        public let done: Int
        public let total: Int
        public var fraction: Double { Double(done) / Double(total) }

        public init?(_ completed: Int?, of total: Int?) {
            guard let completed, let total, total > 0, (0...total).contains(completed) else { return nil }
            done = completed
            self.total = total
        }
    }

    public struct Signal: Identifiable, Sendable, Equatable {
        public let id: ID
        public let phase: Phase
        public let count: Count?
        public init(slot: Slot, token: String, phase: Phase, completed: Int? = nil, total: Int? = nil) {
            id = ID(slot: slot, token: token)
            self.phase = phase
            count = phase == .working ? Count(completed, of: total) : nil
        }
    }

    public let scope: UUID
    public let items: [Signal]
    public let focus: ID?
    public var warnings: Int { items.lazy.filter { $0.phase == .warning }.count }

    /// Later values for the same route replace older ones. Preserve the
    /// order of equal-priority items while progress and badges change.
    public init(scope: UUID, items: [Signal], pinned: ID? = nil) {
        self.scope = scope
        var seen = Set<Slot>()
        let unique = items.reversed().filter { seen.insert($0.id.slot).inserted }.reversed()
        let current = unique.sorted { a, b in
            if a.phase != b.phase { return a.phase.rawValue < b.phase.rawValue }
            return false
        }
        self.items = current
        focus = current.first(where: { $0.id == pinned })?.id ?? current.first?.id
    }

    public func next(after id: ID?) -> ID? {
        guard let id, let index = items.firstIndex(where: { $0.id == id }) else { return items.first?.id }
        return items[(index + 1) % items.count].id
    }

    public func accepts(_ id: ID, from scope: UUID) -> Bool {
        self.scope == scope && items.contains(where: { $0.id == id })
    }

    /// The render lease spans pauses, but only in-flight work should animate.
    /// A staged batch that has not acquired a lease is a separate state.
    public struct ExportStatus: Sendable, Equatable {
        public let phase: Phase?
        public let heldPause: Bool
        public let isWorking: Bool
        public let waiting: Int

        public init(running: Bool, paused: Bool, hasActiveJob: Bool, hasActivePhase: Bool,
                    stopping: Bool, waiting: Int, ready: Int, hasIssue: Bool) {
            self.waiting = max(0, waiting)
            heldPause = running && paused && !hasActiveJob && !hasActivePhase && !stopping && waiting > 0
            isWorking = running && !heldPause
            if hasIssue { phase = .warning }
            else if isWorking { phase = .working }
            else if waiting > 0 { phase = .paused }
            else if ready > 0 { phase = .ready }
            else { phase = nil }
        }
    }

    /// Separate the number checked from the number of copies available.
    /// A Photos result of unknown status must never be treated as saved.
    public struct CropStatus: Sendable, Equatable {
        public let phase: Phase
        public let count: Count?
        public let ready: Int
        public let uncertain: Bool
        public let failed: Int
        public let noBorder: Int
        public let canPause: Bool

        public init?(batch: FastCropBatch?, running: Bool, saving: Bool, hasIssue: Bool) {
            let entries = batch?.items ?? []
            let unchecked = entries.contains { !$0.phase.finishedScan }
            uncertain = !saving && entries.contains { $0.phase == .saveUnknown || $0.phase == .saving }
            failed = entries.filter { $0.phase == .failed }.count
            ready = batch?.readyIDs.count ?? 0
            noBorder = batch?.noBorderCount ?? 0
            canPause = batch != nil && running && !saving && unchecked
            if hasIssue || uncertain { phase = .warning }
            else if running || saving { phase = .working }
            else if failed > 0 { phase = .warning }
            else if unchecked { phase = .paused }
            else if ready > 0 { phase = .ready }
            else if noBorder > 0 { phase = .info }
            else { return nil }
            count = running && !saving && phase == .working ? Count(batch?.scannedCount, of: entries.count) : nil
        }
    }
}
