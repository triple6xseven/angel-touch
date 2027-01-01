// SPDX-License-Identifier: MIT
import Foundation

/// Half-open project time. OUT may sit immediately after the final sample.
public struct TimelineRange: Equatable, Sendable {
    public let startTick: Int64
    public let endTick: Int64

    public init?(startTick: Int64, endTick: Int64) {
        guard startTick >= 0, endTick > startTick else { return nil }
        self.startTick = startTick
        self.endTick = endTick
    }

    init?(_ clip: Clip) {
        let (end, overflow) = clip.timelineStartTicks.addingReportingOverflow(clip.timelineDurationTicks)
        guard !overflow else { return nil }
        self.init(startTick: clip.timelineStartTicks, endTick: end)
    }

    public func intersects(_ clip: Clip) -> Bool {
        guard let span = TimelineRange(clip) else { return false }
        return intersects(span)
    }

    fileprivate func intersects(_ span: TimelineRange) -> Bool {
        return span.startTick < endTick && span.endTick > startTick
    }
}

/// A history bookmark. The batch planner checks membership and clock bounds
/// against the exact project that supplied these identifiers.
public struct TimelineSelection: Equatable, Sendable {
    public let ids: Set<UUID>
    public let primaryID: UUID?
    public let playheadTick: Int64

    public init(ids: Set<UUID>, primaryID: UUID?, playheadTick: Int64) {
        self.ids = ids
        self.primaryID = primaryID
        self.playheadTick = playheadTick
    }
}

public struct TimelineMarker: Identifiable, Equatable, Sendable {
    public enum Color: String, CaseIterable, Sendable {
        case mint, coral, gold, lavender
    }
    public let id: UUID
    public let tick: Int64
    public let color: Color
    public let note: String
}

/// Transient view state only. The host should create a fresh session on open,
/// including when opening a second copy of the exact same draft.
public struct TimelineEditSession: Sendable {
    public var isSelecting = false
    public private(set) var selectedIDs = Set<UUID>()
    public private(set) var inTick: Int64?
    public private(set) var outTick: Int64?
    public private(set) var duration: Int64 = 0
    public internal(set) var lastSnap: TimelineSnapTarget?
    public var snapEnabled = false {
        didSet { if !snapEnabled { lastSnap = nil } }
    }

    // Keep only the identity and edit-clock geometry needed by delayed UI
    // actions. No project, caption arrays, masks or effect stacks are retained.
    private struct Placement: Equatable, Sendable {
        let assetID: UUID
        let track: Int
        let span: TimelineRange

        init?(_ clip: Clip) {
            guard let span = TimelineRange(clip) else { return nil }
            assetID = clip.assetID
            track = clip.track
            self.span = span
        }
    }

    private var placements: [UUID: Placement] = [:]
    private var beforeEmpty: [UUID: Placement]?
    private var notes: [TimelineMarker] = []

    public init() {}

    fileprivate struct WorkingTools: Sendable {
        var notes: [TimelineMarker]
        var inTick: Int64?
        var outTick: Int64?
        let snapEnabled: Bool

        var isEmpty: Bool { notes.isEmpty && inTick == nil && outTick == nil && !snapEnabled }
        mutating func limitRange(to duration: Int64) {
            if let inTick, inTick >= duration { self.inTick = nil }
            if let outTick, outTick > duration { self.outTick = nil }
        }
    }

    fileprivate var workingTools: WorkingTools {
        WorkingTools(notes: notes,inTick: inTick,outTick: outTick,snapEnabled: snapEnabled)
    }

    fileprivate mutating func restoreWorkingTools(_ snapshot: WorkingTools) {
        var value = snapshot
        value.limitRange(to: duration)
        notes = value.notes
        inTick = value.inTick; outTick = value.outTick
        snapEnabled = value.snapEnabled
        clearSelection(); lastSnap = nil
    }

    /// Keep notes outside a shortened project for a subsequent Undo.
    public var markers: [TimelineMarker] {
        guard duration > 0 else { return [] }
        guard let last = notes.last, last.tick > duration else { return notes }
        return Array(notes.prefix { $0.tick <= duration })
    }

    public var range: TimelineRange? {
        guard let inTick, let outTick else { return nil }
        return TimelineRange(startTick: inTick, endTick: outTick)
    }

    /// Without a host epoch, require a surviving clip and original pair. A
    /// duplicate draft with identical IDs still needs a new session on open.
    public mutating func reconcile(with project: Project) {
        let prior = beforeEmpty ?? placements
        var current: [UUID: Placement] = [:]
        current.reserveCapacity(project.clips.count)
        var end: Int64 = 0
        var sharesClip = false
        for clip in project.clips {
            guard let placement = Placement(clip) else { continue }
            current[clip.id] = placement
            end = max(end, placement.span.endTick)
            if prior[clip.id]?.assetID == clip.assetID { sharesClip = true }
        }
        if current.isEmpty {
            // A deletion keeps the originals. Remember the old placements for
            // Undo only, never as targets while the timeline is empty.
            let assets = Set(project.assets.map(\.id))
            guard prior.values.contains(where: { assets.contains($0.assetID) }) else {
                self = Self()
                return
            }
            beforeEmpty = prior
            clearSelection()
        } else {
            if !prior.isEmpty, !sharesClip { self = Self() }
            beforeEmpty = nil
        }
        placements = current
        selectedIDs = selectedIDs.filter { id in
            guard let placement = current[id] else { return false }
            return prior[id]?.assetID == placement.assetID
        }
        duration = end
        if let inTick, inTick >= duration { self.inTick = nil }
        if let outTick, outTick > duration { self.outTick = nil }
        lastSnap = nil
    }

    /// One-clip commands must agree with the visible highlight. During
    /// multi-selection the host keeps its original primary for Undo and Redo.
    /// Neither an empty group nor several clips imply a hidden fallback.
    public func commandTarget(hostID: UUID?) -> UUID? {
        let candidate = isSelecting ? (selectedIDs.count == 1 ? selectedIDs.first : nil) : hostID
        guard let candidate, placements[candidate] != nil else { return nil }
        return candidate
    }

    public mutating func toggle(_ id: UUID) {
        guard placements[id] != nil else { return }
        isSelecting = true
        if !selectedIDs.insert(id).inserted { selectedIDs.remove(id) }
    }

    public mutating func clearSelection() {
        selectedIDs.removeAll()
        isSelecting = false
    }

    public mutating func selectTrack(_ track: Int, in project: Project) {
        select(in: project) { $0.track == track }
    }

    public mutating func selectRange(in project: Project) {
        guard let range else { return }
        select(in: project) { range.intersects($0.span) }
    }

    private mutating func select(in project: Project, matching matches: (Placement) -> Bool) {
        guard !placements.isEmpty, project.clips.count == placements.count else { return }
        var ids = Set<UUID>()
        for clip in project.clips {
            guard let current = placements[clip.id], current == Placement(clip) else { return }
            if matches(current) { ids.insert(clip.id) }
        }
        isSelecting = true
        selectedIDs = ids
    }

    public mutating func restore(_ bookmark: TimelineSelection, in project: Project) {
        reconcile(with: project)
        selectedIDs = bookmark.ids.intersection(placements.keys)
        isSelecting = !selectedIDs.isEmpty
    }

    public mutating func markClip(_ clip: Clip) throws {
        guard let current = placements[clip.id], current == Placement(clip)
        else { throw TimelineError.invalidRange }
        inTick = current.span.startTick
        outTick = current.span.endTick
    }

    public mutating func markIn(at tick: Int64) throws {
        guard tick >= 0, tick < (outTick ?? duration) else { throw TimelineError.invalidRange }
        inTick = tick
    }

    public mutating func markOut(at tick: Int64) throws {
        guard tick > (inTick ?? 0), tick <= duration else { throw TimelineError.invalidRange }
        outTick = tick
    }

    public mutating func clearRange() {
        inTick = nil
        outTick = nil
    }

    @discardableResult
    public mutating func addMarker(at tick: Int64, color: TimelineMarker.Color, note: String) throws -> UUID {
        let id = UUID()
        try store(TimelineMarker(id: id, tick: tick, color: color, note: note))
        return id
    }

    public mutating func updateMarker(id: UUID, at tick: Int64, color: TimelineMarker.Color, note: String) throws {
        guard notes.contains(where: { $0.id == id }) else { throw TimelineError.invalidRange }
        try store(TimelineMarker(id: id, tick: tick, color: color, note: note))
    }

    private mutating func store(_ marker: TimelineMarker) throws {
        guard duration > 0, (0...duration).contains(marker.tick) else { throw TimelineError.invalidRange }
        removeMarker(id: marker.id)
        let index = notes.firstIndex { $0.tick > marker.tick } ?? notes.endIndex
        notes.insert(marker, at: index)
    }

    public mutating func removeMarker(id: UUID) {
        notes.removeAll { $0.id == id }
        if lastSnap?.kind == .marker(id) { lastSnap = nil }
    }
}


/// Ephemeral working notes/range per sequence in one open document. No
/// placement arrays, media, selection, pending gesture or project file is
/// retained. A fresh workspace must pass nil as its previous document.
public struct TimelineSequenceWorkingTools: Sendable {
    private var parked: [UUID: TimelineEditSession.WorkingTools] = [:]
    public init() {}

    public mutating func update(_ session: inout TimelineEditSession,
                                from previous: ProjectDocument?, to document: ProjectDocument) {
        guard let previous else {
            parked.removeAll(); session = TimelineEditSession()
            session.reconcile(with: document.activeProject)
            return
        }
        let switching = previous.activeSequenceID != document.activeSequenceID
        if switching {
            let outgoing = session.workingTools
            if !outgoing.isEmpty { parked[previous.activeSequenceID] = outgoing }
        }
        // A document-wide Undo can edit a dormant sequence. Invalidate
        // unrelated replacements, and never leave a range beyond its end.
        // The current document already bounds the number of sequences.
        for id in Array(parked.keys) {
            guard let before = previous.sequences.first(where: { $0.id == id }),
                  let after = document.sequences.first(where: { $0.id == id }),
                  var tools = parked[id] else { parked.removeValue(forKey:id); continue }
            guard before.clips != after.clips else { continue }
            let anchors = Dictionary(uniqueKeysWithValues: before.clips.map { ($0.id,$0.assetID) })
            guard after.clips.contains(where: { anchors[$0.id] == $0.assetID }) else {
                parked.removeValue(forKey:id); continue
            }
            let duration = after.clips.compactMap(TimelineRange.init).map(\.endTick).max() ?? 0
            tools.limitRange(to: duration)
            if tools.isEmpty { parked.removeValue(forKey:id) } else { parked[id] = tools }
        }
        if switching {
            session = TimelineEditSession()
            session.reconcile(with: document.activeProject)
            if let tools = parked.removeValue(forKey: document.activeSequenceID) {
                session.restoreWorkingTools(tools)
            }
        } else {
            session.reconcile(with: document.activeProject)
        }
    }
}

/// Paused, settled navigation positions for the open document only. The
/// caller stages this value, and adopts it only after successful replacement.
/// Neither a requested-but-pending seek nor playback is carried between tabs.
public struct TimelineSequencePlayheads: Sendable {
    private var parked: [UUID: Int64] = [:]
    public init() {}

    @discardableResult
    public mutating func update(from previous: ProjectDocument?, to document: ProjectDocument,
                                settledOutgoingTick: Int64? = nil) -> Int64? {
        guard let previous else { parked.removeAll(); return nil }
        let switching = previous.activeSequenceID != document.activeSequenceID
        if switching {
            let outgoing = previous.activeSequenceID
            let duration = previous.activeProject.clips.compactMap(TimelineRange.init).map(\.endTick).max() ?? 0
            if let tick = settledOutgoingTick, tick >= 0, duration > 0 {
                parked[outgoing] = min(tick, duration)
            } else { parked.removeValue(forKey:outgoing) }
        }
        for id in Array(parked.keys) {
            guard let before = previous.sequences.first(where: { $0.id == id }),
                  let after = document.sequences.first(where: { $0.id == id }),
                  let tick = parked[id] else { parked.removeValue(forKey:id); continue }
            guard before.clips != after.clips else { continue }
            let anchors = Dictionary(uniqueKeysWithValues: before.clips.map { ($0.id,$0.assetID) })
            guard after.clips.contains(where: { anchors[$0.id] == $0.assetID }) else {
                parked.removeValue(forKey:id); continue
            }
            let duration = after.clips.compactMap(TimelineRange.init).map(\.endTick).max() ?? 0
            if duration > 0 { parked[id] = min(tick,duration) } else { parked.removeValue(forKey:id) }
        }
        let restored = parked.removeValue(forKey:document.activeSequenceID)
        return switching ? restored : nil
    }
}
