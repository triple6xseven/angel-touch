// SPDX-License-Identifier: MIT
import Foundation
import XCTest
@testable import EditingCore

final class PictureCutListOTIOTests: XCTestCase {
    private let scope = PictureCutListOTIO.Scope.pictureTimingOnlyWithOfflineSources
    private func fixture() -> Project {
        let a=MediaAsset(filename:"private-camera-A.mov",kind:.video,durationTicks:1200)
        let b=MediaAsset(filename:"private-camera-A.mov",kind:.video,durationTicks:901)
        let unused=MediaAsset(filename:"private-unused.wav",kind:.audio,durationTicks:1200,
            captionCues:[.init(startTicks:0,durationTicks:24,text:"private transcript")])
        let first=Clip(assetID:a.id,sourceStartTicks:240,sourceDurationTicks:72,timelineStartTicks:48)
        let second=Clip(assetID:b.id,sourceStartTicks:96,sourceDurationTicks:48,timelineStartTicks:144)
        let third=Clip(assetID:a.id,sourceStartTicks:528,sourceDurationTicks:120,timelineStartTicks:192)
        return Project(assets:[b,unused,a],clips:[third,first,second])
    }
    private func dictionary(_ bytes:Data) throws -> [String:Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with:bytes) as? [String:Any])
    }
    private func children(_ top:[String:Any]) throws -> [[String:Any]] {
        let stack=try XCTUnwrap(top["tracks"] as? [String:Any])
        let tracks=try XCTUnwrap(stack["children"] as? [[String:Any]])
        XCTAssertEqual(tracks.count,1)
        XCTAssertEqual(tracks[0]["kind"] as? String,"Video")
        return try XCTUnwrap(tracks[0]["children"] as? [[String:Any]])
    }
    private func time(_ node:[String:Any],_ field:String,rate:Int) throws -> Int64 {
        let range=try XCTUnwrap(node["source_range"] as? [String:Any])
        let stamp=try XCTUnwrap(range[field] as? [String:Any])
        XCTAssertEqual(stamp["rate"] as? Double,Double(rate))
        return try XCTUnwrap(stamp["value"] as? NSNumber).int64Value
    }

    func testExactGapsTrimsAliasesAndUpstreamWitness() throws {
        let project=fixture()
        try project.validate()
        for rate in [PictureCutListOTIO.EditRate.projectClock,.fps25] {
            let result=try PictureCutListOTIO.export(project,scope:scope,rate:rate)
            XCTAssertEqual(result.timelineDurationTicks,312)
            XCTAssertEqual(result.pictureCuts,3)
            XCTAssertEqual(result.gaps,2)
            XCTAssertEqual(result.localBindings.map(\.assetID),[project.clips[1].assetID,project.clips[2].assetID])
            let top=try dictionary(result.data), kids=try children(top)
            XCTAssertEqual(top["OTIO_SCHEMA"] as? String,"Timeline.1")
            if rate == .projectClock {
                XCTAssertTrue(top["global_start_time"] is NSNull)
            } else {
                let origin = try XCTUnwrap(top["global_start_time"] as? [String:Any])
                XCTAssertEqual(origin["OTIO_SCHEMA"] as? String,"RationalTime.1")
                XCTAssertEqual(origin["rate"] as? Double,Double(rate.rawValue))
                XCTAssertEqual(origin["value"] as? Double,0)
            }
            XCTAssertEqual(kids.compactMap{$0["OTIO_SCHEMA"] as? String},["Gap.1","Clip.2","Gap.1","Clip.2","Clip.2"])
            XCTAssertEqual(try kids.map{try time($0,"duration",rate:rate.rawValue)},[48,72,24,48,120].map{Int64($0)/rate.ticksPerUnit})
            XCTAssertEqual(try kids.map{try time($0,"start_time",rate:rate.rawValue)},[0,240,0,96,528].map{Int64($0)/rate.ticksPerUnit})
            for (i,alias) in [(1,"Source 1"),(3,"Source 2"),(4,"Source 1")] {
                XCTAssertEqual(kids[i]["active_media_reference_key"] as? String,"DEFAULT_MEDIA")
                let refs=try XCTUnwrap(kids[i]["media_references"] as? [String:[String:Any]])
                XCTAssertEqual(Set(refs.keys),["DEFAULT_MEDIA"])
                let ref=try XCTUnwrap(refs["DEFAULT_MEDIA"])
                XCTAssertEqual(ref["OTIO_SCHEMA"] as? String,"MissingReference.1")
                XCTAssertEqual(ref["name"] as? String,alias)
                XCTAssertNil(ref["target_url"])
                XCTAssertTrue(ref["available_range"] is NSNull)
            }
            // The independent upstream witness uses these exact produced bytes.
            print("ANGEL_OTIO_WITNESS_\(rate.rawValue)=\(result.data.base64EncodedString())")
        }
    }

    func testSelectedRegionPreservesExactSourceTrimAndInternalGaps() throws {
        let project=fixture(), original=project
        let result=try PictureCutListOTIO.export(project,scope:scope,rate:.fps25,selection:72..<216)
        XCTAssertEqual(result.selection,72..<216)
        XCTAssertEqual(result.timelineDurationTicks,144)
        XCTAssertEqual(result.pictureCuts,3)
        XCTAssertEqual(result.gaps,1)
        XCTAssertEqual(result.eligibleEditRates,[.projectClock,.fps25,.fps50])
        XCTAssertEqual(result.localBindings.map(\.assetID),[project.clips[1].assetID,project.clips[2].assetID])
        let kids=try children(dictionary(result.data))
        XCTAssertEqual(kids.compactMap{$0["OTIO_SCHEMA"] as? String},["Clip.2","Gap.1","Clip.2","Clip.2"])
        XCTAssertEqual(try kids.map{try time($0,"duration",rate:25)},[2,1,2,1])
        XCTAssertEqual(try kids.map{try time($0,"start_time",rate:25)},[11,0,4,22])
        XCTAssertEqual(project,original)
        print("ANGEL_OTIO_RANGE_WITNESS_CUTS=\(result.data.base64EncodedString())")
    }

    func testSelectedRegionPreservesLeadingTrailingGapsAndDoesNotLeakUnusedAliases() throws {
        let project=fixture()
        let result=try PictureCutListOTIO.export(project,scope:scope,rate:.fps25,selection:24..<144)
        XCTAssertEqual(result.timelineDurationTicks,120)
        XCTAssertEqual(result.pictureCuts,1)
        XCTAssertEqual(result.gaps,2)
        XCTAssertEqual(result.localBindings.map(\.assetID),[project.clips[1].assetID])
        let kids=try children(dictionary(result.data))
        XCTAssertEqual(kids.compactMap{$0["OTIO_SCHEMA"] as? String},["Gap.1","Clip.2","Gap.1"])
        XCTAssertEqual(try kids.map{try time($0,"duration",rate:25)},[1,3,1])
        XCTAssertEqual(try kids.map{try time($0,"start_time",rate:25)},[0,10,0])
        let string=try XCTUnwrap(String(data:result.data,encoding:.utf8))
        XCTAssertFalse(string.contains("Source 2"));XCTAssertFalse(string.contains("private"))
        XCTAssertFalse(string.contains("target_url"))
        print("ANGEL_OTIO_RANGE_WITNESS_GAPS=\(result.data.base64EncodedString())")
    }

    func testSelectionConformRefusesRoundingAndUnsupportedOutsideWindow() throws {
        let project=fixture()
        let invalidRanges: [Range<Int64>] = [-1..<24,24..<24,120..<144,312..<313,0..<313]
        for range in invalidRanges {
            XCTAssertThrowsError(try PictureCutListOTIO.export(project,scope:scope,selection:range)) {
                XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.invalidSelection)
            }
        }
        let fine=try PictureCutListOTIO.export(project,scope:scope,selection:73..<216)
        XCTAssertEqual(fine.eligibleEditRates,[.projectClock])
        XCTAssertThrowsError(try PictureCutListOTIO.export(project,scope:scope,rate:.fps25,selection:73..<216)) {
            XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.nonconformingTime)
        }
        var unsupported=project;unsupported.clips[0].reversed=true // outside 24..<144
        XCTAssertThrowsError(try PictureCutListOTIO.export(unsupported,scope:scope,selection:24..<144)) {
            XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.unsupportedClip)
        }
        let full=try PictureCutListOTIO.export(project,scope:scope,rate:.fps25)
        let explicit=try PictureCutListOTIO.export(project,scope:scope,rate:.fps25,selection:0..<312)
        XCTAssertEqual(full.data,explicit.data)
        XCTAssertEqual(full.eligibleEditRates,explicit.eligibleEditRates)
    }

    func testPrivateDetailsDoNotChangeCanonicalBytes() throws {
        let a=fixture(), original=try PictureCutListOTIO.export(a,scope:scope)
        var b=a
        for i in b.assets.indices {
            let old=b.assets[i].id, replacement=UUID()
            b.assets[i].id=replacement
            b.assets[i].filename="different-private-\(i).mov"
            b.assets[i].durationTicks += 600 // full extent is not shared
            for j in b.clips.indices where b.clips[j].assetID==old { b.clips[j].assetID=replacement }
        }
        for i in b.clips.indices { b.clips[i].id=UUID() }
        b.assets.reverse();b.clips.reverse()
        let changed=try PictureCutListOTIO.export(b,scope:scope)
        XCTAssertEqual(changed.data,original.data)
        XCTAssertNotEqual(changed.localBindings,original.localBindings)
        let text=try XCTUnwrap(String(data:original.data,encoding:.utf8))
        for asset in a.assets {
            XCTAssertFalse(text.contains(asset.filename))
            XCTAssertFalse(text.localizedCaseInsensitiveContains(asset.id.uuidString))
        }
        for clip in a.clips { XCTAssertFalse(text.localizedCaseInsensitiveContains(clip.id.uuidString)) }
        XCTAssertFalse(text.contains("private transcript"))
        XCTAssertFalse(text.contains("target_url"))
    }

    func testStrictConformNeverRoundsAndPreservesHugeGapAsOneItem() throws {
        let asset=MediaAsset(filename:"source.mov",kind:.video,durationTicks:2400)
        for rate in PictureCutListOTIO.EditRate.allCases {
            let u=rate.ticksPerUnit
            let clip=Clip(assetID:asset.id,sourceStartTicks:2*u,sourceDurationTicks:3*u,timelineStartTicks:4*u)
            let p=Project(assets:[asset],clips:[clip])
            let result=try PictureCutListOTIO.export(p,scope:scope,rate:rate)
            XCTAssertEqual(result.timelineDurationTicks,7*u)
            let top=try dictionary(result.data)
            if rate == .projectClock { XCTAssertTrue(top["global_start_time"] is NSNull) }
            else {
                let origin=try XCTUnwrap(top["global_start_time"] as? [String:Any])
                XCTAssertEqual(origin["rate"] as? Double,Double(rate.rawValue))
                XCTAssertEqual(origin["value"] as? Double,0)
            }
            if u>1 {
                var bad=p;bad.clips[0].sourceStartTicks += 1
                XCTAssertThrowsError(try PictureCutListOTIO.export(bad,scope:scope,rate:rate)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.nonconformingTime) }
                bad=p;bad.clips[0].timelineStartTicks += 1
                XCTAssertThrowsError(try PictureCutListOTIO.export(bad,scope:scope,rate:rate))
            }
        }
        let giant=Project(assets:[asset],clips:[.init(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:1_000_000_000)])
        let result=try PictureCutListOTIO.export(giant,scope:scope)
        XCTAssertEqual(result.gaps,1)
        XCTAssertEqual(try children(dictionary(result.data)).count,2)
        var overflow=giant
        overflow.clips[0].timelineStartTicks=PictureCutListOTIO.maximumTimeTicks
        XCTAssertThrowsError(try PictureCutListOTIO.export(overflow,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.timeLimit) }
    }

    func testUnsupportedValidGraphsRefuseWithoutMutating() throws {
        let asset=MediaAsset(filename:"source.mov",kind:.video,durationTicks:2400)
        let a=Clip(assetID:asset.id,sourceStartTicks:0,sourceDurationTicks:600)
        var variants=[Clip]()
        var c=a;c.reversed=true;variants.append(c)
        c=a;c.playbackSpeed = .double;variants.append(c)
        c=a;c.colorGrade = .neutral;variants.append(c)
        c=a;c.visualLayout = ClipVisualLayout();variants.append(c)
        c=a;c.track=1;variants.append(c)
        let region=try XCTUnwrap(UnitRegion(x:0.1,y:0.1,width:0.2,height:0.2))
        c=a;c.privacyMask=try XCTUnwrap(PrivacyMask(style:.cover,region:region));variants.append(c)
        c=a;c.cleanPlate=try XCTUnwrap(CleanPlate(region:region,referenceSourceTick:40));variants.append(c)
        c=a;c.audioEnvelope=try XCTUnwrap(ClipAudioEnvelope(sourceStartTicks:0,sourceDurationTicks:600,
            gainPercent:0,fadeInTicks:0,fadeOutTicks:0));variants.append(c)
        c=a;c.velocityPlan=try XCTUnwrap(VelocityPlan(pieces:[
            try XCTUnwrap(VelocityPiece(sourceTicks:200,timelineTicks:100)),
            try XCTUnwrap(VelocityPiece(sourceTicks:400,timelineTicks:500))]));variants.append(c)
        for clip in variants {
            let p=Project(assets:[asset],clips:[clip]), original=p
            try p.validate()
            XCTAssertThrowsError(try PictureCutListOTIO.export(p,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.unsupportedClip) }
            XCTAssertEqual(p,original)
        }
        let next=Clip(assetID:asset.id,sourceStartTicks:600,sourceDurationTicks:600,timelineStartTicks:600)
        let transition=Project(assets:[asset],clips:[a,next],transitions:[.init(fromClipID:a.id,toClipID:next.id,durationTicks:120)])
        try transition.validate()
        XCTAssertThrowsError(try PictureCutListOTIO.export(transition,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.unsupportedTransition) }
        for kind in [MediaAsset.Kind.audio,.image] {
            var other=asset;other.kind=kind
            let p=Project(assets:[other],clips:[a]);try p.validate()
            XCTAssertThrowsError(try PictureCutListOTIO.export(p,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.unsupportedMedia) }
        }
        var captioned=asset;captioned.captionCues=[.init(startTicks:0,durationTicks:20,text:"do not silently discard")]
        let p=Project(assets:[captioned],clips:[a]);try p.validate()
        XCTAssertThrowsError(try PictureCutListOTIO.export(p,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.unsupportedCaptions) }
    }

    func testInvalidEmptyCapacityAndCancellation() async throws {
        XCTAssertThrowsError(try PictureCutListOTIO.export(Project(),scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.empty) }
        var invalid=fixture();invalid.clips.append(invalid.clips[0])
        XCTAssertThrowsError(try PictureCutListOTIO.export(invalid,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.invalidProject) }
        var giant=fixture()
        giant.clips=Array(repeating:giant.clips[0],count:PictureCutListOTIO.maximumClips+1)
        XCTAssertThrowsError(try PictureCutListOTIO.export(giant,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.capacity) }
        var excess=fixture()
        let cue=CaptionCue(startTicks:0,durationTicks:1,text:"not retained")
        excess.assets[1].captionCues=Array(repeating:cue,count:PictureCutListOTIO.maximumCues+1)
        XCTAssertThrowsError(try PictureCutListOTIO.export(excess,scope:scope)) { XCTAssertEqual($0 as? PictureCutListOTIO.Issue,.capacity) }
        let valid=fixture()
        let worker=Task.detached {
            withUnsafeCurrentTask {$0?.cancel()}
            return try PictureCutListOTIO.export(valid,scope:.pictureTimingOnlyWithOfflineSources)
        }
        do { _=try await worker.value;XCTFail("cancelled export produced data") }
        catch is CancellationError {}
    }
}
