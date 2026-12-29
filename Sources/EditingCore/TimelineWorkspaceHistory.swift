// SPDX-License-Identifier: MIT
import Foundation

/// Keeps transient selection bookmarks on the same bounded history edges as
/// project edits. A project can recur after different operations; comparing
/// project values alone cannot identify the correct selection to restore.
public struct TimelineWorkspaceHistory: Sendable {
    private struct Bookmark: Sendable {
        let before: TimelineSelection
        let after: TimelineSelection
    }

    private var history: ProjectHistory
    private var past: [Bookmark?] = []
    private var future: [Bookmark?] = []
    private let capacity: Int

    public init(_ project: Project, capacity: Int = 30) throws {
        self.capacity = max(0, capacity)
        history = try ProjectHistory(project, capacity: self.capacity)
    }

    public var current: Project { history.current }
    public var canUndo: Bool { history.canUndo }
    public var canRedo: Bool { history.canRedo }

    public mutating func edit(_ body: (inout Project) throws -> Void) throws {
        let before = history.current
        var staged = history
        try staged.edit(body)
        guard staged.current != before else { return }
        history = staged
        record(nil)
    }

    /// The caller stages this value alongside media preparation and commits
    /// it only after the actual project has been persisted successfully.
    @discardableResult
    public mutating func apply(_ plan: TimelineBatchEditPlan) throws -> TimelineSelection {
        var staged = history
        let selection = try plan.apply(to: &staged)
        history = staged
        record(Bookmark(before: plan.before, after: selection))
        return selection
    }

    private mutating func appendPast(_ bookmark: Bookmark?) {
        guard capacity > 0 else { return }
        if past.count == capacity { past.removeFirst() }
        past.append(bookmark)
    }

    private mutating func record(_ bookmark: Bookmark?) {
        appendPast(bookmark)
        future.removeAll(keepingCapacity: true)
    }

    /// Nil for a normal edit (which keeps the existing host selection rules).
    @discardableResult
    public mutating func undo() -> TimelineSelection? {
        guard history.canUndo, let bookmark = past.popLast() else { return nil }
        history.undo()
        future.append(bookmark)
        return bookmark?.before
    }

    @discardableResult
    public mutating func redo() -> TimelineSelection? {
        guard history.canRedo, let bookmark = future.popLast() else { return nil }
        history.redo()
        appendPast(bookmark)
        return bookmark?.after
    }
}
