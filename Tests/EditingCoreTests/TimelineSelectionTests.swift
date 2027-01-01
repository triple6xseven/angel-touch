import Foundation
import XCTest
@testable import EditingCore

final class TimelineSelectionTests: XCTestCase {
    private func sample() -> Project {
        let asset = MediaAsset(filename: "movie.mov", kind: .video, durationTicks: 1_200)
        return Project(assets: [asset], clips: [
            Clip(assetID: asset.id, sourceDurationTicks: 600, timelineStartTicks: 300),
            Clip(assetID: asset.id, sourceDurationTicks: 600, playbackSpeed: .double),
            Clip(assetID: asset.id, sourceDurationTicks: 300, timelineStartTicks: 90, track: 1)
        ])
    }

    func testWorkingToolsStayWithSequenceWithoutTransferOfSelection() throws {
        let original = sample()
        var document = try ProjectDocument(legacy: original)
        let a = document.activeSequenceID
        var session = TimelineEditSession(), tools = TimelineSequenceWorkingTools()
        tools.update(&session, from: nil, to: document)
        let first = try session.addMarker(at: 700, color: .gold, note: "First")
        try session.markIn(at: 90); try session.markOut(at: 900)
        session.snapEnabled = true; session.selectTrack(0, in: original)
        var next = document
        let b = try next.create(title: "Second", canvasWidth: 320, canvasHeight: 180)
        tools.update(&session, from: document, to: next); document = next
        XCTAssertTrue(session.markers.isEmpty); XCTAssertNil(session.range); XCTAssertFalse(session.snapEnabled)
        var picture = document.activeProject
        _ = try picture.appendExistingAsset(original.assets[0].id)
        next = document; try next.commitActive(picture, expectedSequenceID: b)
        tools.update(&session, from: document, to: next); document = next
        let second = try session.addMarker(at: 100, color: .mint, note: "Second")
        try session.markIn(at: 10); try session.markOut(at: 800)
        next = document; try next.select(a)
        tools.update(&session, from: document, to: next); document = next
        XCTAssertEqual(session.markers.map(\.id), [first])
        XCTAssertEqual(session.range, TimelineRange(startTick:90,endTick:900))
        XCTAssertTrue(session.snapEnabled); XCTAssertTrue(session.selectedIDs.isEmpty); XCTAssertFalse(session.isSelecting)
        // A document-wide edit can shorten an inactive sequence. Its old
        // range is no longer a valid action when we return.
        next = document; try next.select(b)
        var shortened = next.activeProject
        shortened.clips[0].sourceDurationTicks = 400
        try next.commitActive(shortened, expectedSequenceID:b); try next.select(a)
        tools.update(&session, from:document,to:next); document = next
        next = document; try next.select(b)
        tools.update(&session, from:document,to:next); document = next
        XCTAssertEqual(session.markers.map(\.id), [second]); XCTAssertEqual(session.inTick,10); XCTAssertNil(session.outTick)
        XCTAssertFalse(session.snapEnabled); XCTAssertTrue(session.selectedIDs.isEmpty)
        next = document; try next.remove(b)
        tools.update(&session, from:document,to:next); document = next
        XCTAssertEqual(session.markers.map(\.id), [first])
        next = document; _ = try next.create(title:"New",canvasWidth:320,canvasHeight:180,id:b)
        tools.update(&session, from:document,to:next); document = next
        XCTAssertTrue(session.markers.isEmpty); XCTAssertNil(session.range)
        tools.update(&session, from:nil,to:document)
        XCTAssertTrue(session.markers.isEmpty); XCTAssertFalse(session.snapEnabled)
    }

    func testParkedToolsRejectUnrelatedReplacementAndNeverFollowDuplicate() throws {
        let original = sample()
        var document = try ProjectDocument(legacy:original)
        let a = document.activeSequenceID
        var session = TimelineEditSession(), tools = TimelineSequenceWorkingTools()
        tools.update(&session,from:nil,to:document)
        _ = try session.addMarker(at:100,color:.gold,note:"Only A")
        try session.markIn(at:10); try session.markOut(at:200)
        var next = document
        let b = try next.duplicate(a,title:"Duplicate")
        tools.update(&session,from:document,to:next); document=next
        XCTAssertEqual(document.activeSequenceID,b)
        XCTAssertTrue(session.markers.isEmpty); XCTAssertNil(session.range)
        let bNote = try session.addMarker(at:150,color:.mint,note:"Only B")
        // Replace all of A's clip identities while B is displayed, even
        // though its source assets and time coordinates remain identical.
        next=document; try next.select(a)
        var changed = next.activeProject
        for i in changed.clips.indices { changed.clips[i].id = UUID() }
        try next.commitActive(changed,expectedSequenceID:a);try next.select(b)
        tools.update(&session,from:document,to:next);document=next
        XCTAssertEqual(session.markers.map(\.id),[bNote])
        next=document;try next.select(a)
        tools.update(&session,from:document,to:next);document=next
        XCTAssertTrue(session.markers.isEmpty); XCTAssertNil(session.range)
        // Reopening even the exact same document must not recover B's note.
        tools.update(&session,from:nil,to:document)
        next=document;try next.select(b)
        tools.update(&session,from:document,to:next)
        XCTAssertTrue(session.markers.isEmpty);XCTAssertNil(session.range)
    }

    func testSequencePlayheadsRestoreOnlySettledPositionsAndClampDormantEdits() throws {
        let original=sample()
        var a=try ProjectDocument(legacy:original)
        let first=a.activeSequenceID
        var b=a;let second=try b.duplicate(first,title:"B")
        var positions=TimelineSequencePlayheads()
        XCTAssertNil(positions.update(from:nil,to:a))
        XCTAssertNil(positions.update(from:a,to:b,settledOutgoingTick:700))
        a=b;try a.select(first)
        XCTAssertEqual(positions.update(from:b,to:a,settledOutgoingTick:300),700)
        // B is edited while A is displayed. The old B position is clamped
        // to the current length; its clip identities still survive.
        var changed=a;try changed.select(second)
        var shorter=changed.activeProject
        shorter.clips.removeAll { $0.timelineStartTicks>0 }
        shorter.clips[0].sourceDurationTicks=400
        try changed.commitActive(shorter,expectedSequenceID:second);try changed.select(first)
        XCTAssertNil(positions.update(from:a,to:changed))
        a=changed;b=changed;try b.select(second)
        XCTAssertEqual(positions.update(from:a,to:b,settledOutgoingTick:nil),200)
        XCTAssertNil(positions.update(from:b,to:a,settledOutgoingTick:100),"Unsettled A must not restore a stale point")
        // Reopening, newly duplicated or removed sequences have no parked tick.
        XCTAssertNil(positions.update(from:nil,to:a))
        XCTAssertNil(positions.update(from:a,to:b,settledOutgoingTick:500))
        var without=b;try without.remove(first)
        XCTAssertNil(positions.update(from:b,to:without))
        var new=without;_ = try new.create(title:"Fresh",canvasWidth:320,canvasHeight:180,id:first)
        XCTAssertNil(positions.update(from:without,to:new,settledOutgoingTick:80))
    }

    func testSingleClipCommandsFollowOnlyTheVisibleSelection() throws {
        let p = sample()
        let (host, other) = (p.clips[0].id, p.clips[1].id)
        var s = TimelineEditSession()
        s.reconcile(with: p)
        XCTAssertEqual(s.commandTarget(hostID: host), host)
        XCTAssertNil(s.commandTarget(hostID: UUID()))
        s.isSelecting = true
        XCTAssertNil(s.commandTarget(hostID: host), "V with an empty set must not use a hidden host clip")
        s.toggle(other)
        XCTAssertEqual(s.commandTarget(hostID: host), other)
        XCTAssertEqual(s.commandTarget(hostID: nil), other)
        s.toggle(host)
        XCTAssertNil(s.commandTarget(hostID: host))
        XCTAssertNil(s.commandTarget(hostID: other))
        s.toggle(other)
        XCTAssertEqual(s.commandTarget(hostID: other), host)
        s.clearSelection()
        XCTAssertEqual(s.commandTarget(hostID: other), other)
        XCTAssertNil(s.commandTarget(hostID: nil))
    }

    func testSelectionDoesNotRedirectSingleClipCommandsAfterRemovalOrRestore() {
        let project = sample()
        let (host, other) = (project.clips[0].id, project.clips[1].id)
        var edited = project
        edited.clips.remove(at: 1)
        var s = TimelineEditSession()
        s.reconcile(with: project)
        s.toggle(other)
        let bookmark = TimelineSelection(ids: [other], primaryID: other, playheadTick: 0)
        s.reconcile(with: edited)
        XCTAssertTrue(s.isSelecting)
        XCTAssertNil(s.commandTarget(hostID: host))
        s.restore(bookmark, in: project)
        XCTAssertEqual(s.commandTarget(hostID: host), other)
        XCTAssertEqual(s.selectedIDs, [other])
    }

    func testRangePicksWholeClipsWithActualHalfOpenIntersection() throws {
        let p = sample()
        let ids = p.clips.map(\.id)
        var s = TimelineEditSession()
        s.reconcile(with: p)
        XCTAssertNil(TimelineRange(startTick: -1, endTick: 0))
        XCTAssertNil(TimelineRange(startTick: 200, endTick: 200))
        try s.markOut(at: 300)
        XCTAssertThrowsError(try s.markIn(at: 300))
        XCTAssertThrowsError(try s.markOut(at: 901))
        XCTAssertNil(s.range)
        try s.markIn(at: 90)
        XCTAssertEqual(s.range, TimelineRange(startTick: 90, endTick: 300))
        s.selectRange(in: p)
        XCTAssertTrue(s.isSelecting)
        XCTAssertEqual(s.selectedIDs, [ids[1], ids[2]])
        try s.markOut(at: 900)
        try s.markIn(at: 390)
        XCTAssertThrowsError(try s.markOut(at: 389))
        s.selectRange(in: p)
        XCTAssertEqual(s.selectedIDs, [ids[0]])
        s.selectTrack(0, in: p)
        XCTAssertEqual(s.selectedIDs, [ids[0], ids[1]])
        s.toggle(ids[1])
        XCTAssertEqual(s.selectedIDs, [ids[0]])
        s.clearRange()
        XCTAssertNil(s.inTick)
        XCTAssertNil(s.outTick)
        try s.markClip(p.clips[1])
        XCTAssertEqual(s.range, TimelineRange(startTick: 0, endTick: 300))
        XCTAssertThrowsError(try s.markClip(sample().clips[0]))
        XCTAssertEqual(s.range, TimelineRange(startTick: 0, endTick: 300))
    }

    func testOldPlacementCannotChangeCurrentRangeOrSelectionAfterMove() throws {
        let old = sample()
        var current = old
        current.clips[0].timelineStartTicks += 120
        current.clips[2].track = 3
        try current.validate()
        var session = TimelineEditSession()
        session.reconcile(with: old)
        try session.markClip(old.clips[1])
        session.selectTrack(1, in: old)
        session.reconcile(with: current)
        let range = session.range
        let ids = session.selectedIDs
        // The old interval still fits inside the new project. Checking the UUID
        // and duration alone would authorize the obsolete placement.
        XCTAssertThrowsError(try session.markClip(old.clips[0]))
        XCTAssertThrowsError(try session.markClip(old.clips[2]))
        XCTAssertEqual(session.range, range)
        session.selectTrack(0, in: old)
        XCTAssertEqual(session.selectedIDs, ids)
        session.selectRange(in: old)
        XCTAssertEqual(session.selectedIDs, ids)
        try session.markClip(current.clips[0])
        XCTAssertEqual(session.range, TimelineRange(startTick: 420, endTick: 1_020))
        session.selectTrack(3, in: current)
        XCTAssertEqual(session.selectedIDs, [current.clips[2].id])
    }

    func testReplacingAllClipsFromSameOriginalResetsToolsButUndoRestoresHiddenNotes() throws {
        let original = sample()
        var session = TimelineEditSession()
        session.reconcile(with: original)
        let start = try session.addMarker(at: 0, color: .mint, note: "Start")
        let marker = try session.addMarker(at: 700, color: .gold, note: "First draft only")
        var empty = original
        empty.clips.removeAll()
        session.reconcile(with: empty)
        XCTAssertTrue(session.markers.isEmpty)
        XCTAssertThrowsError(try session.markClip(original.clips[0]))
        session.reconcile(with: original)
        XCTAssertEqual(session.markers.map(\.id), [start, marker])

        try session.markClip(original.clips[1])
        session.selectTrack(0, in: original)
        session.snapEnabled = true
        var replacement = original
        for i in replacement.clips.indices { replacement.clips[i].id = UUID() }
        session.reconcile(with: replacement)
        XCTAssertTrue(session.markers.isEmpty)
        XCTAssertNil(session.range)
        XCTAssertFalse(session.snapEnabled)
        XCTAssertFalse(session.isSelecting)
        XCTAssertTrue(session.selectedIDs.isEmpty)
        session.toggle(original.clips[0].id)
        XCTAssertFalse(session.isSelecting)
    }

    func testReusedClipIDWithDifferentOriginalDropsOnlyThatSelection() throws {
        let original = sample()
        var session = TimelineEditSession()
        session.reconcile(with: original)
        session.selectTrack(0, in: original)
        let marker = try session.addMarker(at: 300, color: .gold, note: "Cut")
        var edited = original
        let replacement = MediaAsset(filename: "new.mov", kind: .video, durationTicks: 1_200)
        edited.assets.append(replacement)
        edited.clips[0].assetID = replacement.id
        try edited.validate()
        session.reconcile(with: edited)
        XCTAssertEqual(session.selectedIDs, [original.clips[1].id])
        XCTAssertEqual(session.markers.map(\.id), [marker])
        XCTAssertThrowsError(try session.markClip(original.clips[0]))
        try session.markClip(edited.clips[0])
        XCTAssertEqual(session.range, TimelineRange(startTick: 300, endTick: 900))
    }

    func testSessionOnlyNotesEditingAndProjectSwitch() throws {
        let p = sample()
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let baseline = try encoder.encode(p)
        var s = TimelineEditSession()
        s.reconcile(with: p)
        let end = try s.addMarker(at: 900, color: .gold, note: "End")
        let first = try s.addMarker(at: 0, color: .mint, note: "Склейка")
        XCTAssertEqual(s.markers.map(\.id), [first, end])
        try s.updateMarker(id: first, at: 480, color: .coral, note: "🎬")
        XCTAssertEqual(s.markers.first?.note, "🎬")
        XCTAssertEqual(s.markers.first?.tick, 480)
        XCTAssertEqual(s.markers.first?.color, .coral)
        XCTAssertThrowsError(try s.updateMarker(id: first, at: -1, color: .gold, note: "Bad"))
        XCTAssertThrowsError(try s.addMarker(at: 901, color: .gold, note: "Bad"))
        XCTAssertEqual(s.markers.count, 2)
        s.removeMarker(id: end)
        XCTAssertEqual(s.markers.map(\.id), [first])
        XCTAssertEqual(try encoder.encode(p), baseline)
        try s.markIn(at: 0)
        s.selectTrack(0, in: p)
        s.reconcile(with: sample())
        XCTAssertTrue(s.markers.isEmpty)
        XCTAssertNil(s.inTick)
        XCTAssertTrue(s.selectedIDs.isEmpty)
        XCTAssertFalse(s.isSelecting)
    }

    func testShorterTimelineDoesNotSeekOutsideProjectOrReselectMissingIDs() throws {
        var p = sample()
        var s = TimelineEditSession()
        s.reconcile(with: p)
        s.selectTrack(0, in: p)
        try s.markIn(at: 180)
        try s.markOut(at: 600)
        try s.addMarker(at: 500, color: .gold, note: "")
        p.clips.removeFirst()
        s.reconcile(with: p)
        XCTAssertEqual(s.selectedIDs, [p.clips[0].id])
        XCTAssertNil(s.outTick)
        XCTAssertTrue(s.markers.isEmpty)
        XCTAssertEqual(s.nudge(390, by: .max), 390)
        XCTAssertEqual(s.nudge(0, by: .min), 0)
        XCTAssertEqual(s.nudge(80, by: 1), 81)
    }

    func testSnapProximityPriorityToggleAndNudgeBypass() throws {
        let p = sample()
        var s = TimelineEditSession()
        s.reconcile(with: p)
        let cuts: [Int64] = [0, 90, 300, 390, 900]
        s.snapEnabled = true
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 450, tolerance: 5), 300)
        XCTAssertEqual(s.lastSnap?.kind, .cut)
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 294, tolerance: 5), 294)
        XCTAssertEqual(s.lastSnap?.kind, .playhead)
        let id = try s.addMarker(at: 290, color: .mint, note: "Cue")
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 300, tolerance: 5), 290)
        XCTAssertEqual(s.lastSnap?.kind, .marker(id))
        XCTAssertEqual(s.nudge(290, by: 1), 291)
        XCTAssertNil(s.lastSnap)
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 450, tolerance: 4), 295)
        XCTAssertNil(s.lastSnap)
        s.snapEnabled = false
        XCTAssertEqual(s.snap(to: 295, cuts: cuts, playhead: 294, tolerance: .max), 295)
        XCTAssertNil(s.lastSnap)
    }
}
