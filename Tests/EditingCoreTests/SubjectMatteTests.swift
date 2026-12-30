// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class SubjectMatteTests:XCTestCase {
    private func grid(_ objects:[(UInt8,Range<Int>,Range<Int>)]) throws->SubjectLabelGrid {
        var labels=[UInt8](repeating:0,count:32*32)
        for (id,xs,ys) in objects {for y in ys {for x in xs {labels[y*32+x]=id}}}
        return try XCTUnwrap(SubjectLabelGrid(width:32,height:32,labels:labels))
    }

    func testFrameLocalIDsReorderedMotionAndLostSubject() throws {
        let start=try grid([(3,3..<11,8..<16),(7,20..<28,8..<16)])
        let selected=try XCTUnwrap(start.select(x:0.2,y:0.35))
        XCTAssertEqual(selected.label,3)
        XCTAssertNil(start.select(x:0.5,y:0.5))
        let moved=try grid([(7,6..<14,8..<16),(3,20..<28,8..<16)])
        let prediction=try XCTUnwrap(UnitRegion(x:6.0/32,y:8.0/32,width:8.0/32,height:8.0/32))
        XCTAssertEqual(moved.associate(previous:selected,predicted:prediction,confidence:0.95)?.label,7)
        XCTAssertNil(moved.associate(previous:selected,predicted:prediction,confidence:0.4))
        let lost=try grid([(3,20..<28,8..<16)])
        XCTAssertNil(lost.associate(previous:selected,predicted:prediction,confidence:0.95))
        let split=try grid([(5,6..<10,8..<16),(9,10..<14,8..<16)])
        XCTAssertNil(split.associate(previous:selected,predicted:prediction,confidence:0.95))
        let merged=try grid([(8,6..<22,8..<16)])
        XCTAssertNil(merged.associate(previous:selected,predicted:prediction,confidence:0.95))
    }

    func testMatteAtomicBackgroundAndRestoreRemap() throws {
        let foreground=MediaAsset(filename:"foreground.mov",kind:.video,durationTicks:2400)
        let background=MediaAsset(filename:"background.mov",kind:.video,durationTicks:1800)
        let maskAsset=MediaAsset(filename:"mask.mov",kind:.subjectMatte,durationTicks:1200)
        let clip=Clip(assetID:foreground.id,sourceStartTicks:300,sourceDurationTicks:1200,timelineStartTicks:600)
        var project=Project(assets:[foreground,background],clips:[clip])
        let spec=try XCTUnwrap(SubjectMatte(assetID:maskAsset.id,sourceStartTicks:300,sourceDurationTicks:1200))
        try project.setSubjectMatte(clipID:clip.id,matte:spec,asset:maskAsset,backgroundID:background.id)
        XCTAssertEqual(project.clips.first?.track,1)
        XCTAssertEqual(project.clips.last?.track,0)
        XCTAssertEqual(project.clips.last?.timelineStartTicks,600)
        XCTAssertEqual(project.clips.last?.audioEnvelope?.gainPercent,0)
        let bytes=try JSONEncoder().encode(project)
        XCTAssertEqual(try JSONDecoder().decode(Project.self,from:bytes),project)
        var bad=project
        bad.clips[0].sourceStartTicks=200
        XCTAssertThrowsError(try bad.validate())
        bad=project;bad.clips.append(Clip(assetID:maskAsset.id,sourceDurationTicks:1200,track:4))
        XCTAssertThrowsError(try bad.validate())
        let manifest=try PortableDraftManifest(title:"Subject",project:project,originals:project.assets.map{.init(id:$0.id,byteCount:10)})
        let mapping=Dictionary(uniqueKeysWithValues:project.assets.map{($0.id,UUID())})
        let restored=try manifest.remappingAssets(mapping)
        XCTAssertEqual(restored.clips[0].subjectMatte?.assetID,mapping[maskAsset.id])
        let document=try ProjectDocument(legacy:project)
        let restoredDocument=try document.remappingAssets(mapping)
        XCTAssertEqual(restoredDocument.activeProject.clips[0].subjectMatte?.assetID,mapping[maskAsset.id])
        XCTAssertEqual(try JSONDecoder().decode(ProjectDocument.self,from:JSONEncoder().encode(document)),document)
    }
    func testFreshBackgroundAdmissionIsOneAtomicEdit() throws {
        let foreground=MediaAsset(filename:"foreground.mov",kind:.video,durationTicks:2400)
        let mask=MediaAsset(filename:"mask.mov",kind:.subjectMatte,durationTicks:1200)
        let clip=Clip(assetID:foreground.id,sourceStartTicks:300,sourceDurationTicks:1200)
        let spec=try XCTUnwrap(SubjectMatte(assetID:mask.id,sourceStartTicks:300,sourceDurationTicks:1200))
        let original=Project(assets:[foreground],clips:[clip])
        let short=MediaAsset(filename:"too-short.mov",kind:.video,durationTicks:600)
        let photo=MediaAsset(filename:"replacement.png",kind:.image,durationTicks:300)
        var candidate=original
        XCTAssertThrowsError(try candidate.setSubjectMatte(clipID:clip.id,matte:spec,asset:mask,
            backgroundID:short.id,backgroundAsset:short))
        XCTAssertEqual(candidate,original)
        XCTAssertThrowsError(try candidate.setSubjectMatte(clipID:clip.id,matte:spec,asset:mask,
            backgroundID:UUID(),backgroundAsset:photo))
        XCTAssertEqual(candidate,original)
        try candidate.setSubjectMatte(clipID:clip.id,matte:spec,asset:mask,
            backgroundID:photo.id,backgroundAsset:photo)
        XCTAssertEqual(candidate.assets.count,3)
        XCTAssertEqual(candidate.clips.count,2)
        XCTAssertEqual(candidate.clips.last?.sourceDurationTicks,1200)
        XCTAssertEqual(candidate.assets.last?.durationTicks,1200)
        var history=try ProjectDocumentHistory(ProjectDocument(legacy:original),capacity:5)
        let active=history.current.activeSequenceID
        try history.edit {try $0.commitActive(candidate,expectedSequenceID:active)}
        XCTAssertEqual(history.current.activeProject,candidate)
        history.undo()
        XCTAssertEqual(history.current.activeProject,original)
        history.redo()
        XCTAssertEqual(history.current.activeProject,candidate)
    }

    func testBackgroundTracksAreIndependentOnReapplyRemoveAndUndo() throws {
        let foreground=MediaAsset(filename:"foreground.mov",kind:.video,durationTicks:2400)
        let a=MediaAsset(filename:"a.png",kind:.image,durationTicks:1200)
        let b=MediaAsset(filename:"b.mov",kind:.video,durationTicks:1800)
        let maskA=MediaAsset(filename:"a-mask.mov",kind:.subjectMatte,durationTicks:1200)
        let maskB=MediaAsset(filename:"b-mask.mov",kind:.subjectMatte,durationTicks:1200)
        let unrelated=MediaAsset(filename:"unrelated.mov",kind:.video,durationTicks:2400)
        let clip=Clip(assetID:foreground.id,sourceStartTicks:300,sourceDurationTicks:1200,timelineStartTicks:600,track:1)
        let lower=Clip(assetID:unrelated.id,sourceDurationTicks:1200,timelineStartTicks:600,track:0)
        let specA=try XCTUnwrap(SubjectMatte(assetID:maskA.id,sourceStartTicks:300,sourceDurationTicks:1200))
        let specB=try XCTUnwrap(SubjectMatte(assetID:maskB.id,sourceStartTicks:300,sourceDurationTicks:1200))
        var history=try ProjectDocumentHistory(ProjectDocument(legacy:Project(assets:[foreground,a,b,unrelated],clips:[clip,lower])),capacity:5)
        let active=history.current.activeSequenceID
        func commit(_ matte:SubjectMatte?,asset:MediaAsset?=nil,background:UUID?=nil) throws {
            var next=history.current.activeProject
            try next.setSubjectMatte(clipID:clip.id,matte:matte,asset:asset,backgroundID:background)
            try history.edit {try $0.commitActive(next,expectedSequenceID:active)}
        }
        try commit(specA,asset:maskA,background:a.id)
        let first=history.current.activeProject
        try commit(specB,asset:maskB,background:b.id)
        let second=history.current.activeProject
        XCTAssertEqual(second.clips.map(\.track),[3,0,1,2])
        XCTAssertEqual(second.clips.map(\.timelineStartTicks),[600,600,600,600])
        XCTAssertEqual(second.clips[1],lower)
        XCTAssertEqual(second.clips[2],first.clips[2])
        try commit(nil)
        let removed=history.current.activeProject
        XCTAssertNil(removed.clips.first?.subjectMatte)
        XCTAssertEqual(Array(removed.clips.dropFirst()),Array(second.clips.dropFirst()))
        history.undo();XCTAssertEqual(history.current.activeProject,second)
        history.undo();XCTAssertEqual(history.current.activeProject,first)
        history.redo();XCTAssertEqual(history.current.activeProject,second)
    }

}
