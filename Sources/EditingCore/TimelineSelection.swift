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

    private var assetIDs = Set<UUID>()
    private var clipIDs = Set<UUID>()
    private var notes: [TimelineMarker] = []

    public init() {}

    /// Keep notes outside a shortened project for a subsequent Undo.
    public var markers: [TimelineMarker] { notes.filter { $0.tick <= duration } }

    public var range: TimelineRange? {
        guard let inTick, let outTick else { return nil }
        return TimelineRange(startTick: inTick, endTick: outTick)
    }

    /// Call on project changes only. A replacement with unrelated originals
    /// should not expose notes from an earlier edit in a reused workspace.
    public mutating func reconcile(with project: Project) {
        let assets = Set(project.assets.map(\.id))
        if !assetIDs.isEmpty, assetIDs.isDisjoint(with: assets) { self = Self() }
        assetIDs = assets
        clipIDs = Set(project.clips.map(\.id))
        selectedIDs.formIntersection(clipIDs)
        duration = project.clips.reduce(0) { max($0, TimelineRange($1)?.endTick ?? 0) }
        if let inTick, inTick >= duration { self.inTick = nil }
        if let outTick, outTick > duration { self.outTick = nil }
        lastSnap = nil
    }

    public mutating func toggle(_ id: UUID) {
        guard clipIDs.contains(id) else { return }
        isSelecting = true
        if !selectedIDs.insert(id).inserted { selectedIDs.remove(id) }
    }

    public mutating func clearSelection() {
        selectedIDs.removeAll()
        isSelecting = false
    }

    public mutating func selectTrack(_ track: Int, in project: Project) {
        isSelecting = true
        selectedIDs = Set(project.clips.lazy.filter { $0.track == track }.map(\.id))
    }

    public mutating func selectRange(in project: Project) {
        guard let range else { return }
        isSelecting = true
        selectedIDs = Set(project.clips.lazy.filter(range.intersects).map(\.id))
    }

    public mutating func restore(_ bookmark: TimelineSelection, in project: Project) {
        reconcile(with: project)
        selectedIDs = bookmark.ids.intersection(clipIDs)
        isSelecting = !selectedIDs.isEmpty
    }

    public mutating func markClip(_ clip: Clip) throws {
        guard clipIDs.contains(clip.id), let span = TimelineRange(clip), span.endTick <= duration
        else { throw TimelineError.invalidRange }
        inTick = span.startTick
        outTick = span.endTick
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
