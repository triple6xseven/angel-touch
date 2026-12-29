import Foundation
import XCTest
@testable import EditingCore

final class TimelineBatchEditPlanTests: XCTestCase {
    private func sample() throws -> Project {
        let cue = CaptionCue(startTicks: 10, durationTicks: 140, text: "Look")
        let asset = MediaAsset(filename: "movie.mov", kind: .video, durationTicks: 1_200, captionCues: [cue])
        let a = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 100,
                     audioEnvelope: ClipAudioEnvelope(sourceStartTicks: 0, sourceDurationTicks: 600,
                                                     gainPercent: 70, fadeInTicks: 20, fadeOutTicks: 100),
                     playbackSpeed: .double)
        let b = Clip(assetID: asset.id, sourceStartTicks: 200, sourceDurationTicks: 600, timelineStartTicks: 400)
        let c = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 1_100)
        let d = Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 75, track: 1)
        let e = Clip(assetID: asset.id, sourceDurationTicks: 300, timelineStartTicks: 900, track: 1)
        var p = Project(assets: [asset], clips: [a, b, c, d, e])
        try p.setMotion(clipID: b.id, preset: .pushIn)
        let region = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.2, width: 0.2, height: 0.2))
        try p.setPrivacyMask(clipID: d.id, mask: try XCTUnwrap(PrivacyMask(style: .cover, region: region)))
        let effect = try XCTUnwrap(TimedPictureEffect(intensityPercent: 80, envelope: .breathe,
                                                     sourceStart: 200, sourceDuration: 600))
        try p.setPictureEffect(clipID: b.id, effect: effect)
        try p.setDip(into: b.id, durationTicks: 240)
        return p
    }

    private func selection(_ p: Project, _ indices: [Int] = [0, 1, 3]) -> TimelineSelection {
        TimelineSelection(ids: Set(indices.map { p.clips[$0].id }),
                          primaryID: indices.first.map { p.clips[$0].id }, playheadTick: 240)
    }

    func testMovePreservesMediaRelativeOffsetsAndOneCanonicalUndoRedo() throws {
        let p = try sample()
        let plan = try TimelineBatchEditPlan(project: p, selection: selection(p), action: .move(by: 100))
        var expected = p
        for index in [0, 1, 3] { expected.clips[index].timelineStartTicks += 100 }
        XCTAssertEqual(plan.projectAfter, expected)
        XCTAssertEqual(try expected.transitionWindows().first?.cut, 500)
        var history = try ProjectHistory(p)
        XCTAssertEqual(try plan.apply(to: &history), plan.after)
        XCTAssertEqual(history.current, expected)
        XCTAssertEqual(plan.after.playheadTick, 340)
        XCTAssertEqual(try plan.undo(in: &history), selection(p))
        XCTAssertEqual(history.current, p)
        XCTAssertFalse(history.canUndo)
        XCTAssertTrue(history.canRedo)
        XCTAssertEqual(try plan.redo(in: &history), plan.after)
        XCTAssertEqual(history.current, expected)
        XCTAssertFalse(history.canRedo)
    }

    func testDuplicatePreservesInternalTransitionsAndReferencesWithNewIDs() throws {
        let p = try sample()
        let plan = try TimelineBatchEditPlan(project: p, selection: selection(p), action: .duplicate)
        let result = plan.projectAfter
        XCTAssertEqual(result.assets, p.assets)
        XCTAssertEqual(Array(result.clips.prefix(p.clips.count)), p.clips)
        let copies = Array(result.clips.dropFirst(p.clips.count))
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(plan.after.ids, Set(copies.map(\.id)))
        XCTAssertTrue(plan.after.ids.isDisjoint(with: plan.before.ids))
        XCTAssertEqual(plan.after.primaryID, copies[0].id)
        for (index, original) in [p.clips[0], p.clips[1], p.clips[3]].enumerated() {
            var copy = original
            copy.id = copies[index].id
            copy.timelineStartTicks += 1_625
            XCTAssertEqual(copies[index], copy)
        }
        XCTAssertEqual(result.transitions.count, 2)
        XCTAssertEqual(result.transitions.last, ClipTransition(fromClipID: copies[0].id,
                                                               toClipID: copies[1].id, durationTicks: 240))
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(result)), result)
    }

    func testRippleVersusDeleteVersusCompact() throws {
        let p = try sample()
        let ids = selection(p, [0, 3])
        let normal = try TimelineBatchEditPlan(project: p, selection: ids, action: .delete)
        let ripple = try TimelineBatchEditPlan(project: p, selection: ids, action: .rippleDelete)
        XCTAssertEqual(normal.projectAfter.clips.map(\.timelineStartTicks), [400, 1_100, 900])
        XCTAssertEqual(ripple.projectAfter.clips.map(\.timelineStartTicks), [100, 800, 300])
        XCTAssertTrue(ripple.projectAfter.transitions.isEmpty)
        XCTAssertEqual(ripple.projectAfter.assets, p.assets)
        let both = try TimelineBatchEditPlan(project: p, selection: selection(p), action: .rippleDelete)
        XCTAssertEqual(both.projectAfter.clips.map(\.timelineStartTicks), [200, 300])
        let compact = try TimelineBatchEditPlan(project: p, selection: selection(p, [0]), action: .closeGaps)
        XCTAssertEqual(compact.projectAfter.clips.map(\.timelineStartTicks), [0, 300, 900, 75, 900])
        XCTAssertEqual(compact.projectAfter.transitions, p.transitions)
        let empty = try TimelineBatchEditPlan(project: p, selection: selection(p, Array(0...4)), action: .delete)
        XCTAssertNil(empty.after.primaryID)
        XCTAssertTrue(empty.after.ids.isEmpty)
        XCTAssertEqual(empty.after.playheadTick, 0)
    }

    func testCloseGapsGroupsSparseTracksInOneHistoryEntry() throws {
        let media = MediaAsset(filename: "sparse.mov", kind: .video, durationTicks: 600)
        let other = Clip(assetID: media.id, sourceDurationTicks: 600, timelineStartTicks: 99, track: .max)
        var clips = [other]
        var ids = Set<UUID>()
        var expected: [Int64] = [99]
        // Interleave sparse lanes in reverse time order. Only one selected clip
        // per lane, but all clips on those lanes participate in compaction.
        for position in (0..<16).reversed() {
            for lane in 0..<512 {
                let clip = Clip(assetID: media.id, sourceDurationTicks: 600,
                                timelineStartTicks: Int64(position * 700 + 41),
                                track: lane * 10_000, playbackSpeed: .double)
                clips.append(clip)
                if position == 15 { ids.insert(clip.id) }
                expected.append(Int64(position * 300))
            }
        }
        let project = Project(assets: [media], clips: clips)
        let selection = TimelineSelection(ids: ids, primaryID: clips[1].id,
                                          playheadTick: clips[1].timelineStartTicks + 299)
        let plan = try TimelineBatchEditPlan(project: project, selection: selection, action: .closeGaps)
        XCTAssertEqual(plan.projectAfter.clips.map(\.timelineStartTicks), expected)
        XCTAssertEqual(plan.projectAfter.clips.map(\.id), clips.map(\.id))
        XCTAssertEqual(plan.projectAfter.clips.first, other)
        XCTAssertEqual(plan.after.playheadTick, 4_799)
        var history = try ProjectHistory(project)
        XCTAssertEqual(try plan.apply(to: &history), plan.after)
        XCTAssertThrowsError(try TimelineBatchEditPlan(project: history.current, selection: plan.after,
                                                       action: .closeGaps)) {
            XCTAssertEqual($0 as? TimelineBatchEditPlan.Failure, .unchanged)
        }
        XCTAssertEqual(try plan.undo(in: &history), selection)
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(history.current, project)
        XCTAssertEqual(try plan.redo(in: &history), plan.after)
    }

    func testCloseGapsRejectsOverlapsAndKeepsExtremeValidatedTicksExact() throws {
        let media = MediaAsset(filename: "long.mov", kind: .video, durationTicks: .max)
        let a = Clip(assetID: media.id, sourceDurationTicks: .max - 4, timelineStartTicks: 1)
        let b = Clip(assetID: media.id, sourceDurationTicks: 2, timelineStartTicks: .max - 2)
        var project = Project(assets: [media], clips: [b, a])
        let selection = TimelineSelection(ids: [b.id], primaryID: b.id, playheadTick: .max - 1)
        let plan = try TimelineBatchEditPlan(project: project, selection: selection, action: .closeGaps)
        XCTAssertEqual(plan.projectAfter.clips.map(\.timelineStartTicks), [Int64.max - 4, 0])
        XCTAssertEqual(plan.after.playheadTick, .max - 3)
        project.clips[0].timelineStartTicks = .max - 4
        XCTAssertThrowsError(try TimelineBatchEditPlan(project: project, selection: selection, action: .closeGaps)) {
            XCTAssertEqual($0 as? TimelineError, .overlappingClips)
        }
    }

    func testRejectsStalePlansDanglingTransitionsCollisionsAndOverflow() throws {
        let p = try sample()
        for delta: Int64 in [-76, 101, .min, .max, 0] {
            XCTAssertThrowsError(try TimelineBatchEditPlan(project: p, selection: selection(p), action: .move(by: delta)))
        }
        XCTAssertThrowsError(try TimelineBatchEditPlan(project: p, selection: selection(p, [0]), action: .move(by: -1))) {
            XCTAssertEqual($0 as? TimelineError, .invalidTransition)
        }
        XCTAssertThrowsError(try TimelineBatchEditPlan(project: p, selection: selection(p, []), action: .delete))
        var history = try ProjectHistory(p)
        let plan = try TimelineBatchEditPlan(project: p, selection: selection(p), action: .delete)
        try history.edit { $0.canvasWidth += 1 }
        let unrelated = history.current
        XCTAssertThrowsError(try plan.apply(to: &history))
        XCTAssertThrowsError(try plan.undo(in: &history))
        XCTAssertEqual(history.current, unrelated)
        history.undo()
        XCTAssertThrowsError(try plan.redo(in: &history))
        XCTAssertTrue(history.canRedo)
        XCTAssertEqual(history.current, p)
    }
}
