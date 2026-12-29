import Foundation
import XCTest
@testable import EditingCore

final class TimelineWorkspaceHistoryTests: XCTestCase {
    private func sample() -> Project {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 1_200)
        let a = Clip(assetID: asset.id, sourceDurationTicks: 300, timelineStartTicks: 100)
        let b = Clip(assetID: asset.id, sourceDurationTicks: 300, timelineStartTicks: 600)
        return Project(assets: [asset], clips: [a, b])
    }

    private func selection(_ p: Project, tick: Int64 = 120, primary: Int = 0) -> TimelineSelection {
        TimelineSelection(ids: Set(p.clips.map(\.id)), primaryID: p.clips[primary].id, playheadTick: tick)
    }

    func testBatchAndRegularEdgesUndoRedoIndependently() throws {
        let original = sample()
        let plan = try TimelineBatchEditPlan(project: original, selection: selection(original), action: .duplicate)
        var history = try TimelineWorkspaceHistory(original)
        XCTAssertEqual(try history.apply(plan), plan.after)
        try history.edit { $0.canvasWidth = 720 }
        let edited = history.current
        XCTAssertNil(history.undo())
        XCTAssertEqual(history.current, plan.projectAfter)
        XCTAssertEqual(history.undo(), plan.before)
        XCTAssertEqual(history.current, original)
        XCTAssertEqual(history.redo(), plan.after)
        XCTAssertNil(history.redo())
        XCTAssertEqual(history.current, edited)
        XCTAssertFalse(history.canRedo)
    }

    func testRepeatedProjectValueDoesNotReuseAnotherEdgesBookmark() throws {
        let original = sample()
        var history = try TimelineWorkspaceHistory(original)
        let forward = try TimelineBatchEditPlan(project: original, selection: selection(original), action: .move(by: 100))
        try history.apply(forward)
        let backward = try TimelineBatchEditPlan(project: history.current,
                                                selection: selection(history.current, tick: 730, primary: 1), action: .move(by: -100))
        try history.apply(backward)
        XCTAssertEqual(history.current, original)
        XCTAssertEqual(history.undo(), backward.before)
        XCTAssertEqual(history.undo(), forward.before)
        XCTAssertEqual(history.redo(), forward.after)
        XCTAssertEqual(history.redo(), backward.after)
    }

    func testStaleAndNoOpPreserveRedoAndCapacity() throws {
        let original = sample()
        var history = try TimelineWorkspaceHistory(original, capacity: 1)
        let plan = try TimelineBatchEditPlan(project: original, selection: selection(original), action: .duplicate)
        try history.apply(plan)
        XCTAssertThrowsError(try history.apply(plan))
        XCTAssertEqual(history.current, plan.projectAfter)
        XCTAssertEqual(history.undo(), plan.before)
        try history.edit { _ in }
        XCTAssertTrue(history.canRedo)
        XCTAssertEqual(history.redo(), plan.after)
        try history.edit { $0.canvasWidth = 720 }
        XCTAssertNil(history.undo())
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.canRedo)
        try history.edit { $0.canvasWidth = 1440 }
        XCTAssertFalse(history.canRedo)
    }

    func testZeroCapacityAndStagedCopy() throws {
        let original = sample()
        let plan = try TimelineBatchEditPlan(project: original, selection: selection(original), action: .delete)
        let live = try TimelineWorkspaceHistory(original)
        var candidate = live
        XCTAssertEqual(try candidate.apply(plan), plan.after)
        XCTAssertTrue(candidate.current.clips.isEmpty)
        XCTAssertEqual(live.current, original)
        XCTAssertFalse(live.canUndo)
        XCTAssertEqual(candidate.undo(), plan.before)
        var noHistory = try TimelineWorkspaceHistory(original, capacity: 0)
        try noHistory.apply(plan)
        XCTAssertFalse(noHistory.canUndo)
        XCTAssertNil(noHistory.undo())
        XCTAssertEqual(noHistory.current, plan.projectAfter)
    }
}
