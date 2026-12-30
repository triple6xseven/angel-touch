// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class DynamicCaptionTests: XCTestCase {
    private func evidenceFixture() throws -> (Project, Clip, DirectorSpeechEvidence) {
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 10_000)
        let clip = Clip(assetID: asset.id, sourceStartTicks: 6001, sourceDurationTicks: 1800)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: clip))
        let evidence = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [
            .init(timestamp: 0.25, duration: 1, text: "GO", recognitionConfidence: 0.8),
            .init(timestamp: 0.25, duration: 0.5, text: "GO", recognitionConfidence: 0.7),
            .init(timestamp: 1, duration: 3, text: "NORTH STAR", recognitionConfidence: 0.9)
        ]))
        return (Project(assets: [asset], clips: [clip]), clip, evidence)
    }

    func testRealGroupOverlapEqualStartAndRawReportedTail() throws {
        let (project,clip,evidence) = try evidenceFixture()
        let draft = try DynamicCaptionDraft(project: project, clipID: clip.id, evidence: evidence)
        let cue = try XCTUnwrap(draft.cues.first)
        let groups = try XCTUnwrap(cue.dynamic).groups
        XCTAssertEqual(draft.cues.count, 1)
        XCTAssertEqual(groups.map(\.text), ["GO", "GO", "NORTH STAR"])
        XCTAssertEqual(Set(groups.map(\.id)).count, 3)
        XCTAssertEqual(groups.map(\.startTicks), [6151,6151,6601])
        XCTAssertEqual(groups.map(\.endTicks), [6751,6451,7801])
        XCTAssertEqual(groups[2].observation?.reportedDurationSeconds, 3)
        XCTAssertEqual(groups[2].observation?.reportedTimestampSeconds, 1)
        XCTAssertEqual(groups[2].observation?.truncatedAtCaptureEnd, true)
        let candidate = try draft.applying(to: project, expectedRevision: draft.revision)
        let timeline = try DynamicCaptionTimeline.prepare(project: candidate)
        func active(_ time: Int64) -> [UUID] {
            timeline.state(atProjectTick: time).flatMap(\.runs).filter(\.isActive).map(\.identity.groupID)
        }
        XCTAssertEqual(active(149), [])
        XCTAssertEqual(active(150), [groups[0].id, groups[1].id])
        XCTAssertEqual(active(450), [groups[0].id])
        XCTAssertEqual(active(600), [groups[0].id, groups[2].id])
        XCTAssertEqual(active(750), [groups[2].id])
        XCTAssertEqual(active(1800), [])
        XCTAssertTrue(candidate.requiresDynamicCaptionFormat)
        // Cue-level Codable is tested here; Project format negotiation is an
        // explicit host integration seam, not a claim about old readers.
        XCTAssertEqual(try JSONDecoder().decode(CaptionCue.self, from: JSONEncoder().encode(cue)), cue)
        XCTAssertNil(project.assets[0].captionCues)
    }

    func testManualCorrectionSplitAndStaleReleaseAreAtomic() throws {
        let (project,clip,evidence) = try evidenceFixture()
        var draft = try DynamicCaptionDraft(project: project, clipID: clip.id, evidence: evidence)
        let cue = try XCTUnwrap(draft.cues.first)
        let group = try XCTUnwrap(cue.dynamic?.groups.last)
        let before = draft.revision
        try draft.correct(cueID: cue.id, groupID: group.id, text: "North Star", start: 6701, end: 7801, expectedRevision: before)
        let edited = try XCTUnwrap(draft.cues.first?.dynamic?.groups.last)
        XCTAssertEqual(edited.id, group.id)
        XCTAssertEqual(edited.observation, group.observation)
        XCTAssertTrue(edited.textEdited && edited.timingEdited)
        XCTAssertNil(edited.displayedRecognitionConfidence)
        XCTAssertNotEqual(draft.revision, before)
        let copy = draft
        XCTAssertThrowsError(try draft.correct(cueID: cue.id, groupID: group.id, text: "stale", start: 6701, end: 7801, expectedRevision: before))
        XCTAssertEqual(draft, copy)
        try draft.split(cueID: cue.id, groupID: group.id, at: 7200, leftText: "North", rightText: "Star", expectedRevision: draft.revision)
        let split = try XCTUnwrap(draft.cues.first?.dynamic?.groups)
        XCTAssertEqual(split.suffix(2).map(\.origin), [.manual,.manual])
        XCTAssertEqual(split.suffix(2).map(\.observation), [group.observation,group.observation])
        XCTAssertEqual(split.suffix(2).map(\.startTicks), [6701,7200])
        XCTAssertEqual(split.suffix(2).map(\.endTicks), [7200,7801])
        let result = try draft.applying(to: project, expectedRevision: draft.revision)
        var history = try ProjectHistory(project)
        try history.edit { $0 = result }
        history.undo()
        XCTAssertEqual(history.current, project)
        history.redo()
        XCTAssertEqual(history.current, result)
        var different = project; different.canvasWidth += 2
        XCTAssertThrowsError(try draft.applying(to: different, expectedRevision: draft.revision))
    }

    func testLegacyNilAndExplicitEmptyStayDifferentAndLongGroupIsNotSplit() throws {
        let (base,clip,evidence) = try evidenceFixture()
        let emptyDraft = try DynamicCaptionDraft(project: base, clipID: clip.id)
        XCTAssertFalse(emptyDraft.changed)
        XCTAssertEqual(try emptyDraft.applying(to: base, expectedRevision: emptyDraft.revision), base)
        var empty = base; empty.assets[0].captionCues = []
        XCTAssertThrowsError(try DynamicCaptionDraft(project: empty, clipID: clip.id, evidence: evidence))
        let legacy = CaptionCue(startTicks: 6001, durationTicks: 1800, text: "one two three")
        let payload = try legacy.resolvedDynamicPayload()
        XCTAssertEqual(payload.groups.count, 1)
        XCTAssertEqual(payload.groups.first?.origin, .legacyCue)
        XCTAssertNil(payload.groups.first?.observation)
        let decoded = try JSONDecoder().decode(CaptionCue.self, from: JSONEncoder().encode(legacy))
        XCTAssertNil(decoded.dynamic)
        let asset = MediaAsset(filename: "long.mov", kind: .video, durationTicks: 3600)
        let longer = Clip(assetID: asset.id, sourceDurationTicks: 3600)
        let scope = try XCTUnwrap(DirectorScope(asset: asset, clip: longer))
        let long = try XCTUnwrap(DirectorSpeechEvidence(scope: scope, capture: scope.range, samples: [
            .init(timestamp: 0.1, duration: 4, text: "one two", recognitionConfidence: nil)
        ]))
        let pages = try long.dynamicCues()
        XCTAssertEqual(pages.count, 1)
        XCTAssertEqual(pages[0].durationTicks, 2400)
        XCTAssertEqual(pages[0].dynamic?.groups.count, 1)
    }

    func testPartialFragmentRetainsOnlyIntersectingGroupsAndOriginalObservation() throws {
        let (project,clip,speech) = try evidenceFixture()
        let draft = try DynamicCaptionDraft(project: project, clipID: clip.id, evidence: speech)
        let cue = try XCTUnwrap(draft.cues.first)
        let left = try XCTUnwrap(cue.dynamicFragment(in: 6151..<6301, id: cue.id))
        let right = try XCTUnwrap(cue.dynamicFragment(in: 6751..<7801, id: UUID()))
        XCTAssertEqual(left.dynamic?.groups.map(\.text), ["GO","GO"])
        XCTAssertEqual(right.dynamic?.groups.map(\.text), ["NORTH STAR"])
        XCTAssertEqual(right.dynamic?.groups.first?.observation, cue.dynamic?.groups.last?.observation)
        XCTAssertTrue(right.dynamic?.groups.first?.clippedBySelection == true)
        var ids = Set<UUID>()
        try CaptionCue.validate([left,right], start: 0, end: 10_000, seen: &ids)
    }

    private func velocityFixture() throws -> (Project, UUID, UUID) {
        let g = DynamicCaptionGroup(text: "GO", startTicks: 1701, endTicks: 1921, origin: .manual)
        let p = DynamicCaptionPayload(groups: [g], style: .init(preset: .kinetic))
        let cue = CaptionCue(startTicks: 1701, durationTicks: 220, text: p.displayText, dynamic: p)
        let asset = MediaAsset(filename: "ramp.mov", kind: .video, durationTicks: 3600, captionCues: [cue])
        let v = try XCTUnwrap(VelocityPlan(pieces: [try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 300)),
                                                  try XCTUnwrap(VelocityPiece(sourceTicks: 600, timelineTicks: 1200))]))
        let clip = Clip(assetID: asset.id, sourceStartTicks: 1200, sourceDurationTicks: 1200,
                        timelineStartTicks: 200, velocityPlan: v)
        return (Project(assets: [asset], clips: [clip]),clip.id,g.id)
    }

    func testVelocitySplitTrimFreezeLikeGapAndRepeatedSourceUseSameClock() throws {
        let (base,id,groupID) = try velocityFixture()
        func active(_ p: Project, tick: Int64, frame: Bool = false) throws -> [DynamicCaptionRunState] {
            let t = try DynamicCaptionTimeline.prepare(project: p)
            return (frame ? t.frameState(atProjectTick: tick) : t.state(atProjectTick: tick)).flatMap(\.runs).filter(\.isActive)
        }
        let t = try DynamicCaptionTimeline.prepare(project: base)
        XCTAssertEqual(t.pages.first?.groups.first?.timeline, 450..<742)
        XCTAssertEqual(try active(base,tick: 440,frame: true).count, 0)
        XCTAssertEqual(try active(base,tick: 460,frame: true).first?.identity.groupID, groupID)
        XCTAssertEqual(try active(base,tick: 740,frame: true).count, 1)
        XCTAssertEqual(try active(base,tick: 760,frame: true).count, 0)
        var split = base
        let second = try split.split(clipID: id, atTimelineTick: 500)
        for tick in 448...744 {
            let before = t.state(atProjectTick: Int64(tick)).flatMap(\.runs).filter(\.isActive)
            let after = try active(split,tick: Int64(tick))
            XCTAssertEqual(before.map(\.identity.groupID), after.map(\.identity.groupID))
            XCTAssertEqual(before.map(\.emphasis), after.map(\.emphasis))
        }
        var trim = base
        try trim.trim(clipID: id, sourceStartTicks: 1500, sourceDurationTicks: 480)
        XCTAssertEqual(try DynamicCaptionTimeline.prepare(project: trim).pages.first?.groups.first?.timeline, 450..<742)
        var duplicate = base
        var occurrence = base.clips[0]; occurrence.id = UUID(); occurrence.timelineStartTicks = 2200
        duplicate.clips.append(occurrence)
        let repeated = try DynamicCaptionTimeline.prepare(project: duplicate)
        XCTAssertEqual(repeated.pages.map { $0.groups[0].timeline }, [450..<742,2450..<2742])
        XCTAssertNotEqual(repeated.pages[0].groups[0].identity, repeated.pages[1].groups[0].identity)
        // Model the output of Freeze insertion without assuming #55 has
        // landed: a clean still on track zero plus the rippled tail.
        let still = MediaAsset(filename: "hold.png", kind: .image, durationTicks: 600)
        split.assets.append(still)
        let tail = try XCTUnwrap(split.clips.firstIndex(where: { $0.id == second }))
        split.clips[tail].timelineStartTicks += 600
        split.clips.append(Clip(assetID: still.id, sourceDurationTicks: 600, timelineStartTicks: 500))
        XCTAssertEqual(try active(split,tick: 499).count, 1)
        XCTAssertEqual(try active(split,tick: 500).count, 0)
        XCTAssertEqual(try active(split,tick: 1099).count, 0)
        XCTAssertEqual(try active(split,tick: 1100).count, 1)
        XCTAssertEqual(try active(split,tick: 1342).count, 0)
    }

    func testFrameQuantizationNeverExtendsUnobservedGroupsAndReduceMotionKeepsMembership() throws {
        let group = DynamicCaptionGroup(text: "GO", startTicks: 601, endTicks: 619, origin: .manual)
        let cue = CaptionCue(startTicks: 601, durationTicks: 18, text: "GO", dynamic: .init(groups: [group], style: .init(preset: .kinetic)))
        let asset = MediaAsset(filename: "tiny.mov", kind: .video, durationTicks: 1200, captionCues: [cue])
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1200)
        let plan = try DynamicCaptionTimeline.prepare(project: Project(assets: [asset], clips: [clip]))
        XCTAssertEqual(plan.unsampledGroups.count, 1)
        XCTAssertEqual(plan.frameState(atProjectTick: 610), [])
        XCTAssertEqual(plan.state(atProjectTick: 601).first?.runs.first?.isActive, true)
        XCTAssertEqual(plan.state(atProjectTick: 601, reduceMotion: true).first?.runs.first?.emphasis, 1)
        XCTAssertEqual(plan.state(atProjectTick: 619), [])
    }

    func testExplicitEmptyAfterRemovingRecognitionDraftAndLegacyWhitespace() throws {
        let (base,clip,evidence) = try evidenceFixture()
        var draft = try DynamicCaptionDraft(project:base,clipID:clip.id,evidence:evidence)
        while let cue = draft.cues.first, let group = cue.dynamic?.groups.first {
            try draft.remove(cueID:cue.id,groupID:group.id,expectedRevision:draft.revision)
        }
        XCTAssertTrue(draft.changed)
        XCTAssertEqual(try draft.applying(to:base,expectedRevision:draft.revision).assets[0].captionCues, [])
        var legacy = base
        legacy.assets[0].captionCues = [CaptionCue(startTicks:6001,durationTicks:1000,text:"one  two\nthree")]
        var styleDraft = try DynamicCaptionDraft(project:legacy,clipID:clip.id)
        try styleDraft.setStyle(.init(preset:.neon),expectedRevision:styleDraft.revision)
        XCTAssertEqual(styleDraft.cues[0].text,"one  two\nthree")
        XCTAssertEqual(styleDraft.cues[0].dynamic?.groups[0].text,"one two three")
    }

    func testUnusedDynamicAssetDoesNotChangeLegacyBurnPath() throws {
        let cue = CaptionCue(startTicks:120,durationTicks:600,text:"LEGACY")
        let legacy = MediaAsset(filename:"a.mov",kind:.video,durationTicks:1200,captionCues:[cue])
        let group = DynamicCaptionGroup(text:"unused",startTicks:100,endTicks:200,origin:.manual)
        let dynamic = MediaAsset(filename:"b.mov",kind:.video,durationTicks:1200,captionCues:[
            CaptionCue(startTicks:100,durationTicks:100,text:"unused",dynamic:.init(groups:[group],style:.init()))])
        let project = Project(assets:[legacy,dynamic],clips:[Clip(assetID:legacy.id,sourceDurationTicks:1200)])
        XCTAssertTrue(project.requiresDynamicCaptionFormat)
        XCTAssertFalse(project.hasProjectedDynamicCaptions)
        let plan=try XCTUnwrap(CaptionBurnPlan.make(project:project,style:.minimal))
        XCTAssertNil(plan.dynamic)
        XCTAssertEqual(plan.style,.minimal)
    }

    func testTrimmedDynamicPagePlainProjectionMatchesRenderedGroups() throws {
        let first = DynamicCaptionGroup(text: "FIRST", startTicks: 100, endTicks: 200, origin: .manual)
        let second = DynamicCaptionGroup(text: "SECOND", startTicks: 500, endTicks: 700, origin: .manual)
        let cue = CaptionCue(startTicks: 100, durationTicks: 600, text: "FIRST SECOND",
                             dynamic: .init(groups: [first, second], style: .init()))
        let asset = MediaAsset(filename: "trim.mov", kind: .video, durationTicks: 1200, captionCues: [cue])
        let clip = Clip(assetID: asset.id, sourceStartTicks: 400, sourceDurationTicks: 400)
        let project = Project(assets: [asset], clips: [clip])
        let plain = try CaptionTimeline.projected(project: project)
        let rendered = try DynamicCaptionTimeline.prepare(project: project)
        XCTAssertEqual(plain.map(\.text), ["SECOND"])
        XCTAssertEqual(rendered.pages.first?.groups.map { $0.group.text }, ["SECOND"])
        XCTAssertEqual(plain.first?.startTicks, rendered.pages.first?.timeline.lowerBound)
        XCTAssertEqual(plain.first?.durationTicks, 300)
        let srt = try CaptionTimeline.srt(project: project)
        XCTAssertTrue(srt.contains("SECOND"))
        XCTAssertFalse(srt.contains("FIRST"))
        let burn = try XCTUnwrap(CaptionBurnPlan.make(project: project, style: .classic))
        XCTAssertEqual(burn.intervals.map(\.text), ["SECOND"])
        XCTAssertNotNil(burn.dynamic)
        // The untrimmed source retains both words as one page, with the
        // original gap and exact group timing unchanged.
        let full = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 1200)])
        XCTAssertEqual(try CaptionTimeline.projected(project: full).map(\.text), ["FIRST SECOND"])
        XCTAssertEqual(try DynamicCaptionTimeline.prepare(project: full).pages.first?.groups.map(\.timeline),
                       [100..<200, 500..<700])
    }

    func testDynamicPageGapDoesNotCreateGhostTextOrChangeLegacyBurn() throws {
        let first = DynamicCaptionGroup(text: "FIRST", startTicks: 100, endTicks: 200, origin: .manual)
        let second = DynamicCaptionGroup(text: "SECOND", startTicks: 500, endTicks: 700, origin: .manual)
        let asset = MediaAsset(filename: "gap.mov", kind: .video, durationTicks: 1200, captionCues: [
            CaptionCue(startTicks: 100, durationTicks: 600, text: "FIRST SECOND",
                       dynamic: .init(groups: [first, second], style: .init()))])
        let gap = Clip(assetID: asset.id, sourceStartTicks: 200, sourceDurationTicks: 300)
        let project = Project(assets: [asset], clips: [gap])
        XCTAssertTrue(project.requiresDynamicCaptionFormat)
        XCTAssertFalse(project.hasProjectedDynamicCaptions)
        XCTAssertTrue(try CaptionTimeline.projected(project: project).isEmpty)
        XCTAssertTrue(try DynamicCaptionTimeline.prepare(project: project).pages.isEmpty)
        XCTAssertNil(try CaptionBurnPlan.make(project: project, style: .classic))
        let legacy = MediaAsset(filename: "legacy.mov", kind: .video, durationTicks: 600, captionCues: [
            CaptionCue(startTicks: 0, durationTicks: 600, text: "LEGACY")])
        let mixed = Project(assets: [asset, legacy], clips: [gap,
            Clip(assetID: legacy.id, sourceDurationTicks: 600, timelineStartTicks: 300)])
        let plan = try XCTUnwrap(CaptionBurnPlan.make(project: mixed, style: .minimal))
        XCTAssertNil(plan.dynamic)
        XCTAssertEqual(plan.style, .minimal)
        XCTAssertEqual(plan.intervals.map(\.text), ["LEGACY"])
        XCTAssertFalse(try CaptionTimeline.srt(project: mixed).contains("FIRST"))
        XCTAssertFalse(try CaptionTimeline.srt(project: mixed).contains("SECOND"))
    }

    func testCollapsedGroupStillRefusesBurnWithoutInventingPlainText() throws {
        let group = DynamicCaptionGroup(text: "TINY", startTicks: 1, endTicks: 2, origin: .manual)
        let asset = MediaAsset(filename: "fast.mov", kind: .video, durationTicks: 1200, captionCues: [
            CaptionCue(startTicks: 0, durationTicks: 120, text: "TINY",
                       dynamic: .init(groups: [group], style: .init()))])
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1200, playbackSpeed: .quadruple)
        let project = Project(assets: [asset], clips: [clip])
        XCTAssertTrue(project.hasProjectedDynamicCaptions)
        XCTAssertTrue(try CaptionTimeline.projected(project: project).isEmpty)
        let dynamic = try DynamicCaptionTimeline.prepare(project: project)
        XCTAssertEqual(dynamic.collapsedGroups.map(\.groupID), [group.id])
        XCTAssertThrowsError(try CaptionBurnPlan.make(project: project, style: .classic)) {
            XCTAssertEqual($0 as? CaptionBurnPlanError, .unrepresentableInterval)
        }
    }

    func testReversedDynamicGapSkipsOnlyProvenEmptySourceIntersection() throws {
        let first = DynamicCaptionGroup(text: "FIRST", startTicks: 100, endTicks: 200, origin: .manual)
        let second = DynamicCaptionGroup(text: "SECOND", startTicks: 500, endTicks: 700, origin: .manual)
        let asset = MediaAsset(filename: "gap-reversed.mov", kind: .video, durationTicks: 1200, captionCues: [
            CaptionCue(startTicks: 100, durationTicks: 600, text: "FIRST SECOND",
                       dynamic: .init(groups: [first, second], style: .init()))])
        func reversed(_ start: Int64, _ duration: Int64, asset: MediaAsset) -> Project {
            Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceStartTicks: start,
                                                 sourceDurationTicks: duration, reversed: true)])
        }
        let gap = reversed(200, 300, asset: asset)
        XCTAssertFalse(gap.hasProjectedDynamicCaptions)
        do {
            let plain = try CaptionTimeline.projected(project: gap)
            let dynamic = try DynamicCaptionTimeline.prepare(project: gap)
            let burn = try CaptionBurnPlan.make(project: gap, style: .classic)
            XCTAssertTrue(plain.isEmpty)
            XCTAssertTrue(dynamic.pages.isEmpty)
            XCTAssertNil(burn)
        } catch {
            XCTFail("BASELINE_REVERSED_EMPTY_DYNAMIC_GAP_REJECTED: \(error)")
        }
        for touched in [reversed(199, 301, asset: asset), reversed(200, 301, asset: asset)] {
            XCTAssertTrue(touched.hasProjectedDynamicCaptions)
            XCTAssertThrowsError(try CaptionTimeline.projected(project: touched)) {
                XCTAssertEqual($0 as? CaptionTimelineError, .reversedCaption)
            }
            XCTAssertThrowsError(try DynamicCaptionTimeline.prepare(project: touched)) {
                XCTAssertEqual($0 as? CaptionTimelineError, .reversedCaption)
            }
        }
        let legacy = MediaAsset(filename: "legacy.mov", kind: .video, durationTicks: 1200, captionCues: [
            CaptionCue(startTicks: 100, durationTicks: 600, text: "LEGACY")])
        let touchingLegacy = reversed(200, 300, asset: legacy)
        XCTAssertThrowsError(try CaptionTimeline.projected(project: touchingLegacy))
        XCTAssertThrowsError(try DynamicCaptionTimeline.prepare(project: touchingLegacy))
    }

}
