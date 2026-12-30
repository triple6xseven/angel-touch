import Foundation

/// A document-level transaction log. Switching the viewed sequence is not
/// an edit; undo/redo never replaces another sequence with the active clip
/// list. Storage must persist the resulting full document atomically.
public struct ProjectDocumentHistory: Sendable {
    public private(set) var current: ProjectDocument
    private var past: [ProjectDocument] = []
    private var future: [ProjectDocument] = []
    private let capacity: Int

    public init(_ document: ProjectDocument, capacity: Int = 30) throws {
        try document.validate()
        current = document
        self.capacity = min(128, max(0, capacity))
    }
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    public mutating func select(_ id: UUID) throws {
        try current.select(id)
    }

    public mutating func edit(_ body: (inout ProjectDocument) throws -> Void) throws {
        var next = current
        try body(&next)
        try next.validate()
        guard next != current else { return }
        if capacity > 0 {
            if past.count == capacity { past.removeFirst() }
            past.append(current)
        }
        current = next
        future.removeAll(keepingCapacity: true)
    }

    public mutating func undo() {
        guard var prior = past.popLast() else { return }
        future.append(current)
        // Keep the viewed sequence if it still exists in the restored state.
        // If a sequence creation itself was undone, its prior active ID wins.
        try? prior.select(current.activeSequenceID)
        current = prior
    }

    public mutating func redo() {
        guard var next = future.popLast() else { return }
        past.append(current)
        try? next.select(current.activeSequenceID)
        current = next
    }
}
