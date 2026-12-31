import Foundation

/// A document-level transaction log. Switching the viewed sequence is not
/// an edit; undo/redo never replaces another sequence with the active clip
/// list. Storage must persist the resulting full document atomically.
public struct ProjectDocumentHistory: Sendable {
    public private(set) var current: ProjectDocument
    public struct BatchBookmark: Sendable {
        public let sequenceID: UUID
        public let before: TimelineSelection
        public let after: TimelineSelection
        public init(sequenceID: UUID, before: TimelineSelection, after: TimelineSelection) {
            self.sequenceID=sequenceID;self.before=before;self.after=after
        }
    }
    private struct Entry: Sendable {
        let document: ProjectDocument
        let batch: BatchBookmark?
    }
    private var past: [Entry] = []
    private var future: [Entry] = []
    private let capacity: Int

    public init(_ document: ProjectDocument, capacity: Int = 30) throws {
        try document.validate()
        current = document
        self.capacity = min(128, max(0, capacity))
    }
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    /// Describe the real change independently of the currently viewed tab.
    /// A source-level change can affect several sequences at once.
    public enum Impact: Equatable, Sendable {
        case sequence(id: UUID, title: String)
        case sequences(count: Int)
        case mediaCatalog
    }

    public var undoImpact: Impact? { past.last.map { Self.impact(from: current, to: $0.document) } }
    public var redoImpact: Impact? { future.last.map { Self.impact(from: current, to: $0.document) } }

    public var undoBatch: BatchBookmark? { past.last?.batch }
    public var redoBatch: BatchBookmark? { future.last?.batch }

    private static func impact(from source: ProjectDocument, to destination: ProjectDocument) -> Impact {
        let before = Dictionary(uniqueKeysWithValues: source.sequences.map { ($0.id, $0) })
        let after = Dictionary(uniqueKeysWithValues: destination.sequences.map { ($0.id, $0) })
        var changed = Set(before.keys).union(after.keys).filter { before[$0] != after[$0] }

        // Catalog changes can change inactive clips even when the sequence
        // payload itself is unchanged (captions, still duration, etc.).
        let beforeAssets = Dictionary(uniqueKeysWithValues: source.assets.map { ($0.id, $0) })
        let afterAssets = Dictionary(uniqueKeysWithValues: destination.assets.map { ($0.id, $0) })
        let changedAssets = Set(beforeAssets.keys).union(afterAssets.keys).filter {
            beforeAssets[$0] != afterAssets[$0]
        }
        if !changedAssets.isEmpty {
            for sequence in source.sequences + destination.sequences where
                sequence.clips.contains(where: { changedAssets.contains($0.assetID) || ($0.subjectMatte.map {changedAssets.contains($0.assetID)} ?? false) }) {
                changed.insert(sequence.id)
            }
        }
        if changed.count == 1, let id = changed.first,
           let sequence = before[id] ?? after[id] {
            return .sequence(id: id, title: sequence.title)
        }
        return changed.isEmpty ? .mediaCatalog : .sequences(count: changed.count)
    }

    public mutating func select(_ id: UUID) throws {
        try current.select(id)
    }

    public mutating func edit(batch: BatchBookmark? = nil, _ body: (inout ProjectDocument) throws -> Void) throws {
        var next = current
        try body(&next)
        try next.validate()
        guard next != current else { return }
        if capacity > 0 {
            if past.count == capacity { past.removeFirst() }
            past.append(Entry(document:current,batch:batch))
        }
        current = next
        future.removeAll(keepingCapacity: true)
    }

    public mutating func undo() {
        guard let entry=past.popLast() else { return }
        var prior=entry.document
        future.append(Entry(document:current,batch:entry.batch))
        // Keep the viewed sequence if it still exists in the restored state.
        // If a sequence creation itself was undone, its prior active ID wins.
        try? prior.select(current.activeSequenceID)
        current = prior
    }

    public mutating func redo() {
        guard let entry=future.popLast() else { return }
        var next=entry.document
        past.append(Entry(document:current,batch:entry.batch))
        try? next.select(current.activeSequenceID)
        current = next
    }
}
