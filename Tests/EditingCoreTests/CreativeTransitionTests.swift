import Foundation
import XCTest
@testable import EditingCore

final class CreativeTransitionTests:XCTestCase {
    private func fixture()->Project {
        let photo=MediaAsset(filename:"c.png",kind:.image,durationTicks:1800)
        return Project(assets:[photo],clips:(0..<4).map {Clip(assetID:photo.id,sourceDurationTicks:600,timelineStartTicks:Int64($0)*600)})
    }

    private func version(_ p:Project)throws->Int {
        let object=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(p)) as? [String:Any])
        return try XCTUnwrap(object["version"] as? Int)
    }

    func testStyleSchemaLegacyAndNoTimelineChange()throws {
        var p=fixture();let original=p;let id=p.clips[1].id
        try p.setDip(into:id,durationTicks:240)
        XCTAssertEqual(try version(p),2)
        for style in ClipTransition.Style.allCases where style != .black {
            try p.setTransition(into:id,durationTicks:240,style:style)
            XCTAssertEqual(try version(p),12)
            XCTAssertEqual(p.clips,original.clips)
            XCTAssertEqual(p.assets,original.assets)
            let window=try XCTUnwrap(p.transitionWindows().first)
            XCTAssertEqual(window.style,style)
            XCTAssertEqual(window.amount(at:Double(window.start)),0)
            XCTAssertEqual(window.amount(at:Double(window.cut)),1)
            XCTAssertEqual(window.amount(at:Double(window.end)),0)
            XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
            var object=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(p)) as? [String:Any])
            object["version"]=2
            XCTAssertThrowsError(try JSONDecoder().decode(Project.self,from:JSONSerialization.data(withJSONObject:object)))
        }
        try p.setTransition(into:id,durationTicks:nil,style:.white)
        XCTAssertEqual(p,original)
    }

    func testCreativeStyleSurvivesSequenceDuplicationAndSubjectMatteVersion() throws {
        let photo=MediaAsset(filename:"c.png",kind:.image,durationTicks:1800)
        let video=MediaAsset(filename:"f.mov",kind:.video,durationTicks:600)
        let matte=MediaAsset(filename:"m.mov",kind:.subjectMatte,durationTicks:600)
        let spec=try XCTUnwrap(SubjectMatte(assetID:matte.id,sourceStartTicks:0,sourceDurationTicks:600))
        let first=Clip(assetID:photo.id,sourceDurationTicks:600)
        let second=Clip(assetID:photo.id,sourceDurationTicks:600,timelineStartTicks:600)
        var subject=Clip(assetID:video.id,sourceDurationTicks:600,track:1)
        subject.subjectMatte=spec
        var p=Project(assets:[photo,video,matte],clips:[first,second,subject])
        XCTAssertEqual(try version(p),11)
        try p.setTransition(into:second.id,durationTicks:240,style:.softBlur)
        XCTAssertEqual(try version(p),12)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
        var wrong=try XCTUnwrap(try JSONSerialization.jsonObject(with:JSONEncoder().encode(p)) as? [String:Any])
        wrong["version"]=11
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self,from:JSONSerialization.data(withJSONObject:wrong)))
        var document=try ProjectDocument(legacy:p)
        let source=document.activeSequenceID
        _=try document.duplicate(source,title:"Second")
        XCTAssertEqual(document.activeProject.transitions.first?.style,.softBlur)
        XCTAssertEqual(document.activeProject.transitions.first?.durationTicks,240)
        XCTAssertEqual(document.activeProject.clips.last?.subjectMatte,spec)
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self,from:JSONEncoder().encode(document)),document)
    }

    func testNeighborBoundAndStackSchema()throws {
        var p=fixture()
        let id=p.clips[1].id,second=p.clips[2].id
        try p.setTransition(into:id,durationTicks:600,style:.white)
        XCTAssertEqual(p.maximumTransitionDuration(into:second),600)
        let before=p
        XCTAssertThrowsError(try p.setTransition(into:second,durationTicks:602,style:.zoom))
        XCTAssertEqual(p,before)
        try p.setTransition(into:second,durationTicks:600,style:.zoom)
        let a=try XCTUnwrap(TimedPictureEffect(style:.cinematicGlow,intensityPercent:50,envelope:.steady,sourceStart:0,sourceDuration:600))
        let b=try XCTUnwrap(TimedPictureEffect(style:.filmGrain,intensityPercent:50,envelope:.steady,sourceStart:0,sourceDuration:600))
        try p.setPictureEffects(clipID:id,effects:[a,b])
        XCTAssertEqual(try version(p),12)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
        let windows=try p.transitionWindows()
        XCTAssertEqual(windows.map(\.style),[.white,.zoom])
        try p.setTransition(into:id,durationTicks:nil,style:.black)
        try p.setTransition(into:second,durationTicks:nil,style:.black)
        XCTAssertEqual(try version(p),10)
    }
    func testMultiZoneAndCreativeTransitionPersistAcrossSequenceCopy() throws {
        var p=fixture()
        let layout=try XCTUnwrap(ClipVisualLayout(webcam:.full,extraWindows:[.full,.full]))
        p.clips[0].visualLayout=layout
        try p.setTransition(into:p.clips[1].id,durationTicks:240,style:.white)
        XCTAssertEqual(try version(p),13)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(p)),p)
        var document=try ProjectDocument(legacy:p)
        _=try document.duplicate(document.activeSequenceID,title:"Multi")
        XCTAssertEqual(document.activeProject.clips[0].visualLayout,layout)
        XCTAssertEqual(document.activeProject.transitions.first?.style,.white)
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self,from:JSONEncoder().encode(document)),document)
    }

    func testInactiveNewLayoutCannotSilentlyDowngradePortableBackup() throws {
        var edited = fixture()
        edited.clips[0].visualLayout = try XCTUnwrap(ClipVisualLayout(webcam: .full,
            extraWindows: [.full, .full]))
        try edited.setTransition(into: edited.clips[1].id, durationTicks: 240, style: .zoom)
        var document = try ProjectDocument(legacy: edited)
        let editedID = document.activeSequenceID
        let blankID = try document.create(title: "Blank", canvasWidth: 1080, canvasHeight: 1920)
        XCTAssertEqual(document.activeSequenceID, blankID)
        XCTAssertTrue(document.activeProject.clips.isEmpty)
        let manifest = try PortableDraftManifest(title: "Compatibility", document: document,
            originals: edited.assets.map { .init(id: $0.id, byteCount: 100) })
        let roundTrip = try PortableDraftManifest.decode(manifest.encoded())
        XCTAssertEqual(try roundTrip.document?.project(sequenceID: editedID), edited)
        XCTAssertEqual(roundTrip.document?.activeSequenceID, blankID)

        // The new feature may exist only in an inactive sequence. A forged
        // old schema must still reject the complete manifest, not drop it.
        var raw = try XCTUnwrap(JSONSerialization.jsonObject(with: manifest.encoded()) as? [String: Any])
        var encodedDocument = try XCTUnwrap(raw["document"] as? [String: Any])
        var records = try XCTUnwrap(encodedDocument["sequences"] as? [[String: Any]])
        XCTAssertEqual(records.count, 2)
        var timeline = try XCTUnwrap(records[0]["timeline"] as? [String: Any])
        XCTAssertEqual(timeline["version"] as? Int, 13)
        timeline["version"] = 11
        records[0]["timeline"] = timeline
        encodedDocument["sequences"] = records
        raw["document"] = encodedDocument
        XCTAssertThrowsError(try PortableDraftManifest.decode(JSONSerialization.data(withJSONObject: raw)))
    }

}
