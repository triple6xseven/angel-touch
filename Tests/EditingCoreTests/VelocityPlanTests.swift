import Foundation
import XCTest
@testable import EditingCore

final class VelocityPlanTests: XCTestCase {
    private func piece(_ s: Int64, _ t: Int64) throws -> VelocityPiece {
        try XCTUnwrap(VelocityPiece(sourceTicks: s, timelineTicks: t))
    }

    func testCanonicalPlanUsesExistingTimeMapAndConstantRates() throws {
        let p = try XCTUnwrap(VelocityPlan(pieces: [
            try piece(300,600), try piece(300,600), try piece(1200,600), try piece(400,400)
        ]))
        XCTAssertEqual(p.pieces, [try piece(600,1200), try piece(1200,600), try piece(400,400)])
        XCTAssertEqual(p.sourceDuration, 2200)
        XCTAssertEqual(p.timelineDuration, 2200)
        XCTAssertFalse(p.isUnitSpeed) // equal total duration does NOT imply 1×.
        let map = try XCTUnwrap(p.timeMap(sourceStart: 100, timelineStart: 50))
        XCTAssertEqual(map.sourceBoundary(atTimelineTick: 1250), 700)
        XCTAssertEqual(map.timelineRange(forSourceRange: 700..<1900), 1250..<1850)
        XCTAssertEqual(map.sourceSample(atTimelineTick: 1550), 1300)
        for speed in PlaybackSpeed.allCases {
            let c = try XCTUnwrap(VelocityPlan.constant(sourceTicks: 1200, speed: speed))
            XCTAssertEqual(c.timelineDuration, speed.duration(forSourceTicks: 1200))
        }
        XCTAssertTrue(try XCTUnwrap(VelocityPlan.constant(sourceTicks: 77, speed: nil)).isUnitSpeed)
    }

    func testExhaustiveRationalSplitsDoNotRoundOrChangeSamplePositions() throws {
        for s in Int64(1)...18 {
            for t in Int64(1)...18 where s <= 4*t && t <= 4*s {
                let p = try XCTUnwrap(VelocityPlan(pieces: [try piece(s,t), try piece(5,5)]))
                let original = try XCTUnwrap(p.timeMap(sourceStart: 13, timelineStart: 29))
                for offset in Int64(1)..<p.timelineDuration {
                    let exact = offset >= t || (offset*s).isMultiple(of: t)
                    let result = p.split(atTimelineOffset: offset)
                    XCTAssertEqual(result != nil, exact, "\(s)/\(t) split \(offset)")
                    guard let (l,r) = result else { continue }
                    XCTAssertEqual(l.sourceDuration+r.sourceDuration,p.sourceDuration)
                    XCTAssertEqual(l.timelineDuration+r.timelineDuration,p.timelineDuration)
                    let lm = try XCTUnwrap(l.timeMap(sourceStart: 13, timelineStart: 29))
                    let rm = try XCTUnwrap(r.timeMap(sourceStart: 13+l.sourceDuration,timelineStart: 29+offset))
                    for tick in original.timelineStart..<original.timelineEnd {
                        XCTAssertEqual((tick < rm.timelineStart ? lm : rm).sourceSample(atTimelineTick: tick),
                                       original.sourceSample(atTimelineTick: tick))
                    }
                    let sourceSplit = try XCTUnwrap(p.split(atSourceOffset: l.sourceDuration))
                    XCTAssertEqual(sourceSplit.left, l)
                    XCTAssertEqual(sourceSplit.right, r)
                }
            }
        }
    }

    func testTrackIntersectionPreservesAbsoluteGapsAndRatios() throws {
        let p = try XCTUnwrap(VelocityPlan(pieces: [
            try piece(600,1200), try piece(1200,600), try piece(400,400)
        ]))
        let spans = try XCTUnwrap(p.nativeSpans(sourceStart: 100, timelineStart: 50,
                                                intersecting: 400..<2000))
        XCTAssertEqual(spans, [
            .init(sourceStart: 400, sourceDuration: 300, timelineStart: 650, timelineDuration: 600),
            .init(sourceStart: 700, sourceDuration: 1200, timelineStart: 1250, timelineDuration: 600),
            .init(sourceStart: 1900, sourceDuration: 100, timelineStart: 1850, timelineDuration: 100)
        ])
        XCTAssertNil(p.nativeSpans(sourceStart: 100, timelineStart: 50, intersecting: 701..<2000))
        XCTAssertEqual(p.nativeSpans(sourceStart: 100, timelineStart: 50, intersecting: 0..<90),[])
        let slice = try XCTUnwrap(p.slice(sourceOffsets: 300..<1900))
        XCTAssertEqual(slice.pieces, [try piece(300,600),try piece(1200,600),try piece(100,100)])
        XCTAssertNil(p.slice(sourceOffsets: 601..<1000))
        XCTAssertNil(p.slice(sourceOffsets: 2..<2))
        XCTAssertNil(p.slice(sourceOffsets: 0..<2201))
    }

    func testOverflowAndRateBoundariesRejectWithoutTrapping() throws {
        XCTAssertNil(VelocityPiece(sourceTicks: 4, timelineTicks: 17))
        XCTAssertNil(VelocityPiece(sourceTicks: 17, timelineTicks: 4))
        XCTAssertNil(VelocityPiece(sourceTicks: 0, timelineTicks: 1))
        XCTAssertNil(VelocityPiece(sourceTicks: -1, timelineTicks: 1))
        let enormous = try piece(Int64.max,Int64.max)
        XCTAssertNil(VelocityPlan(pieces: [enormous,try piece(1,1)]))
        let valid = try XCTUnwrap(VelocityPlan(pieces:[enormous]))
        XCTAssertNil(valid.timeMap(sourceStart: 1,timelineStart: 0))
        XCTAssertNil(valid.nativeSpans(sourceStart: 0,timelineStart: 1))
        XCTAssertNil(VelocityPlan(pieces: Array(repeating: try piece(1,1),count: VelocityPlan.maximumPieces+1)))
    }

    func testStrictStandaloneDecodeAndCanonicalRoundTrip() throws {
        let valid = try XCTUnwrap(VelocityPlan(pieces: [try piece(1,2),try piece(3,6),try piece(8,4)]))
        XCTAssertEqual(try JSONDecoder().decode(VelocityPlan.self,from: JSONEncoder().encode(valid)),valid)
        for json in ["[]","[{\"sourceTicks\":0,\"timelineTicks\":1}]",
                     "[{\"sourceTicks\":100,\"timelineTicks\":1}]",
                     "[" + Array(repeating:"{\"sourceTicks\":1,\"timelineTicks\":1}",count:257).joined(separator:",") + "]"] {
            XCTAssertThrowsError(try JSONDecoder().decode(VelocityPlan.self,from: Data(json.utf8)))
        }
    }
}

extension VelocityPlanTests {
    private func fixture() throws -> (Project, Clip, Clip, Clip, VelocityPlan) {
        let a = MediaAsset(filename: "picture.mov", kind: .video, durationTicks: 10_000)
        let sound = MediaAsset(filename: "sound.wav", kind: .audio, durationTicks: 9000)
        let selected = Clip(assetID: a.id, sourceStartTicks: 200, sourceDurationTicks: 2400,
                            timelineStartTicks: 100)
        let later = Clip(assetID: a.id, sourceStartTicks: 4000, sourceDurationTicks: 600, timelineStartTicks: 2700)
        let independent = Clip(assetID: sound.id, sourceDurationTicks: 900, timelineStartTicks: 700, track: 1)
        let plan = try XCTUnwrap(VelocityPlan(pieces: [try piece(600,1200),try piece(1200,600),try piece(600,600)]))
        return (Project(assets:[a,sound],clips:[selected,later,independent]),selected,later,independent,plan)
    }

    private func schema(_ p: Project) throws -> Int? {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String:Any])
        return object["version"] as? Int
    }

    func testProjectV8RoundTripLaneRippleAndRestoreLegacySchema() throws {
        var (p,selected,later,independent,_) = try fixture()
        let newPlan=try XCTUnwrap(VelocityPlan(pieces:[try piece(600,1200),try piece(1200,2400),try piece(600,300)]))
        let old=p
        try p.setVelocityPlan(clipID:selected.id,plan:newPlan)
        XCTAssertEqual(p.clips[0].velocityPlan,newPlan)
        XCTAssertEqual(p.clips[0].timelineDurationTicks,3900)
        XCTAssertEqual(p.clips[1].timelineStartTicks,later.timelineStartTicks+1500)
        XCTAssertEqual(p.clips[2],independent)
        XCTAssertEqual(p.assets,old.assets)
        XCTAssertEqual(try schema(p),Project.velocityFormatVersion)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
        let archive = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String:Any]
        var forged=archive; forged["version"]=Project.speedFormatVersion
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,from:JSONSerialization.data(withJSONObject:forged)))
        try p.setPlaybackSpeed(clipID:selected.id,speed:nil)
        XCTAssertEqual(p,old)
        XCTAssertEqual(try schema(p),Project.formatVersion)
    }

    func testProjectSplitTrimAndUndoPreserveRationalSegments() throws {
        var (p,selected,_,_,plan)=try fixture()
        try p.setVelocityPlan(clipID:selected.id,plan:plan)
        let retimed=p
        var history=try ProjectHistory(p)
        let splitTick=selected.timelineStartTicks+1300
        let newID=UUID()
        try history.edit { candidate in
            _=try candidate.split(clipID:selected.id,atTimelineTick:splitTick,newID:newID)
        }
        let split=history.current
        let left=try XCTUnwrap(split.clips.first { $0.id == selected.id })
        let right=try XCTUnwrap(split.clips.first { $0.id == newID })
        XCTAssertEqual(left.timelineDurationTicks,1300)
        XCTAssertEqual(right.timelineStartTicks,splitTick)
        let original=try XCTUnwrap(retimed.clips[0].timeMap)
        for t in original.timelineStart..<original.timelineEnd {
            XCTAssertEqual((t < splitTick ? left : right).timeMap?.sourceSample(atTimelineTick:t),
                           original.sourceSample(atTimelineTick:t))
        }
        history.undo(); XCTAssertEqual(history.current,retimed)
        history.redo(); XCTAssertEqual(history.current,split)
        try p.trim(clipID:selected.id,sourceStartTicks:500,sourceDurationTicks:1500)
        XCTAssertEqual(p.clips[0].timelineStartTicks,700)
        XCTAssertEqual(p.clips[0].velocityPlan?.pieces,[try piece(300,600),try piece(1200,600)])
        let before=p
        XCTAssertThrowsError(try p.rippleTrim(clipID:selected.id,sourceStartTicks:499,sourceDurationTicks:1500))
        XCTAssertEqual(p,before)
    }

    func testInvalidMixedStateAndUnalignedEditsAreTransactional() throws {
        var (p,selected,_,_,plan)=try fixture()
        try p.setVelocityPlan(clipID:selected.id,plan:plan)
        let baseline=p
        XCTAssertThrowsError(try p.split(clipID:selected.id,atTimelineTick:101))
        XCTAssertEqual(p,baseline)
        XCTAssertThrowsError(try p.reverse(clipID:selected.id))
        XCTAssertEqual(p,baseline)
        XCTAssertThrowsError(try p.setVelocityPlan(clipID:selected.id,plan:VelocityPlan.constant(sourceTicks:1,speed:nil)))
        XCTAssertEqual(p,baseline)
        var malformed=p
        malformed.clips[0].playbackSpeed = .half
        XCTAssertThrowsError(try malformed.validate())
        malformed=p; malformed.clips[0].sourceDurationTicks-=1
        XCTAssertThrowsError(try malformed.validate())
    }
}

extension VelocityPlanTests {
    func testVariableRateMotionAndBeatGuideUseSharedTimeMap() throws {
        let p=try XCTUnwrap(VelocityPlan(pieces:[try piece(600,1200),try piece(600,300)]))
        let motion=ClipMotion(preset:.pushIn,sourceStartTicks:400,sourceEndTicks:1600)
        let base=Clip(assetID:UUID(),sourceStartTicks:400,sourceDurationTicks:1200,
                      timelineStartTicks:100,motion:motion)
        var variable=base; variable.velocityPlan=p
        let reference=try XCTUnwrap(MotionPath(clip:base))
        let actual=try XCTUnwrap(MotionPath(clip:variable))
        let map=try XCTUnwrap(variable.timeMap)
        for t in stride(from:0.0,through:1500.0,by:7.5) {
            let source=try XCTUnwrap(map.sourceOffset(elapsedTimelineTicks:t))
            XCTAssertEqual(actual.pose(elapsedTicks:t).zoom,reference.pose(elapsedTicks:source).zoom,accuracy:1e-10)
        }
        let beats=BeatAnalysis(markers:[BeatMarker(time:0.5,strength:0.8),BeatMarker(time:1.0,strength:0.8),
                                         BeatMarker(time:1.5,strength:0.8)],estimatedBPM:120)
        let guide=try XCTUnwrap(BeatGuide(analysis:beats,sourceClip:variable))
        XCTAssertEqual(guide.timelineTicks,[700,1300,1450])
        XCTAssertNil(guide.estimatedBPM,"There is no single BPM for a variable-rate track")
    }
}

extension VelocityPlanTests {
    func testPresetsKeepEverySourceTickAndDistinctRationalRates() throws {
        for preset in VelocityPreset.allCases {
            XCTAssertNil(preset.plan(sourceDuration:1))
            for duration in Int64(1000)...1024 {
                let plan=try XCTUnwrap(preset.plan(sourceDuration:duration))
                XCTAssertEqual(plan.sourceDuration,duration)
                XCTAssertGreaterThan(plan.pieces.count,4)
                XCTAssertTrue(plan.pieces.allSatisfy{$0.sourceTicks >= 60 && $0.timelineTicks >= 20})
                XCTAssertFalse(plan.isUnitSpeed)
                let map=try XCTUnwrap(plan.timeMap(sourceStart:42,timelineStart:200))
                var t:Int64=200,s:Int64=42
                for piece in plan.pieces {
                    XCTAssertEqual(map.sourceBoundary(atTimelineTick:t),s)
                    t+=piece.timelineTicks;s+=piece.sourceTicks
                }
                XCTAssertEqual(s,42+duration)
                XCTAssertEqual(t,map.timelineEnd)
            }
        }
    }
}

extension VelocityPlanTests {
    func testFastMotionNearClockLimitUsesOutputExtent() throws {
        let plan = try XCTUnwrap(VelocityPlan(pieces: [try piece(600,150),try piece(600,300)]))
        let clip = Clip(assetID: UUID(), sourceDurationTicks: 1200,
                        timelineStartTicks: Int64.max - 450,
                        motion: ClipMotion(preset: .pushIn, sourceStartTicks: 0, sourceEndTicks: 1200),
                        velocityPlan: plan)
        XCTAssertEqual(clip.timeMap?.timelineEnd, Int64.max)
        let path = try XCTUnwrap(MotionPath(clip: clip))
        XCTAssertEqual(path.pose(elapsedTicks: 0).zoom, 1, accuracy: 1e-10)
        XCTAssertEqual(path.pose(elapsedTicks: 450).zoom, 1.22, accuracy: 1e-10)
    }

    func testPortableDraftRetainsVelocityAfterMediaIDRemap() throws {
        var (p,selected,_,_,plan) = try fixture()
        try p.setVelocityPlan(clipID: selected.id, plan: plan)
        try p.setMotion(clipID: selected.id, preset: .pushIn)
        let manifest = try PortableDraftManifest(title: "Retimed draft", project: p,
            originals: p.assets.map { .init(id: $0.id, byteCount: 123) })
        let decoded = try PortableDraftManifest.decode(manifest.encoded())
        XCTAssertEqual(decoded, manifest)
        let ids = Dictionary(uniqueKeysWithValues: p.assets.map { ($0.id, UUID()) })
        let remapped = try decoded.remappingAssets(ids)
        XCTAssertEqual(try schema(remapped), Project.velocityFormatVersion)
        for (old,new) in zip(p.clips,remapped.clips) {
            XCTAssertEqual(old.timeMap,new.timeMap)
            XCTAssertEqual(old.velocityPlan,new.velocityPlan)
            XCTAssertEqual(old.motion,new.motion)
            XCTAssertEqual(ids[old.assetID],new.assetID)
        }
    }
}
