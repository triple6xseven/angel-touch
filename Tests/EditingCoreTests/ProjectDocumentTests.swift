import XCTest
@testable import EditingCore

final class ProjectDocumentTests: XCTestCase {
    private func fixture() throws -> Project {
        let source = MediaAsset(filename: "shared.mov", kind: .video, durationTicks: 3000)
        let first = Clip(assetID: source.id, sourceDurationTicks: 600)
        let second = Clip(assetID: source.id, sourceStartTicks: 600, sourceDurationTicks: 900, timelineStartTicks: 600)
        var project = Project(assets: [source], clips: [first, second])
        try project.setDip(into: second.id, durationTicks: 200)
        return project
    }

    func testLegacyAdoptionAndTwoIndependentSequencesUseOneCatalog() throws {
        let original = try fixture()
        let flat = try JSONEncoder().encode(original)
        let reopened = try JSONDecoder().decode(ProjectDocument.self, from: flat)
        XCTAssertEqual(reopened.activeProject, original)
        XCTAssertEqual(reopened.activeSequenceID, ProjectDocument.legacySequenceID)
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: flat), original)
        var document = reopened
        let portrait = document.activeSequenceID
        let landscape = try document.create(title: "Wide story", canvasWidth: 1920, canvasHeight: 1080)
        XCTAssertEqual(document.activeProject.clips, [])
        var edit = document.activeProject
        edit.clips = [Clip(assetID: original.assets[0].id, sourceDurationTicks: 1200)]
        try document.commitActive(edit, expectedSequenceID: landscape)
        let encoded = try JSONEncoder().encode(document)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual((json["assets"] as? [[String: Any]])?.count, 1)
        let records = try XCTUnwrap(json["sequences"] as? [[String: Any]])
        XCTAssertEqual(records.count, 2)
        for record in records {
            XCTAssertNil((record["timeline"] as? [String: Any])?["assets"])
        }
        let decoded = try JSONDecoder().decode(ProjectDocument.self, from: encoded)
        XCTAssertEqual(decoded, document)
        XCTAssertEqual(try decoded.project(sequenceID: portrait), original)
        XCTAssertEqual(decoded.activeProject.canvasWidth, 1920)
        XCTAssertThrowsError(try document.commitActive(edit, expectedSequenceID: portrait))
    }

    func testDuplicateRemapsTransitionAndClipIDsWithoutCopyingMedia() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let source = document.activeSequenceID
        let copy = try document.duplicate(source, title: "Alt")
        let copied = document.activeProject
        XCTAssertEqual(copied.assets, original.assets)
        XCTAssertTrue(Set(copied.clips.map(\.id)).isDisjoint(with: Set(original.clips.map(\.id))))
        XCTAssertEqual(copied.transitions.first?.fromClipID, copied.clips.first?.id)
        XCTAssertEqual(copied.transitions.first?.toClipID, copied.clips.last?.id)
        XCTAssertEqual(copied.transitions.first?.durationTicks, original.transitions.first?.durationTicks)
        try document.remove(source)
        XCTAssertEqual(document.assets, original.assets)
        XCTAssertEqual(document.activeSequenceID, copy)
        XCTAssertThrowsError(try document.remove(copy))
    }

    func testSharedAssetIdentityAndDuplicateClipRejectedAtomically() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let id = try document.create(title: "New", canvasWidth: 100, canvasHeight: 100)
        let before = document
        var forged = document.activeProject
        forged.assets[0].filename = "other.mov"
        XCTAssertThrowsError(try document.commitActive(forged, expectedSequenceID: id))
        XCTAssertEqual(document, before)
        var collision = document.activeProject
        collision.clips = [original.clips[0]]
        XCTAssertThrowsError(try document.commitActive(collision, expectedSequenceID: id))
        XCTAssertEqual(document, before)
    }

    func testFailClosedInvalidEnvelopeVersionActiveAndCatalogOverride() throws {
        let document = try ProjectDocument(legacy: fixture())
        let bytes = try JSONEncoder().encode(document)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        func rejected(_ mutation: (inout [String: Any]) -> Void) throws {
            var json = original; mutation(&json)
            XCTAssertThrowsError(try JSONDecoder().decode(ProjectDocument.self, from: JSONSerialization.data(withJSONObject: json)))
        }
        try rejected { $0["documentVersion"] = 99 }
        try rejected { $0.removeValue(forKey: "documentVersion") }
        try rejected { $0["activeSequenceID"] = UUID().uuidString }
        try rejected {
            var rows = $0["sequences"] as! [[String: Any]]
            var timeline = rows[0]["timeline"] as! [String: Any]
            timeline["assets"] = $0["assets"]; rows[0]["timeline"] = timeline
            $0["sequences"] = rows
        }
    }

    func testAppendSharedSourceThenSwitchAndRetainUnusedOriginals() throws {
        var document = try ProjectDocument(legacy: fixture())
        let originalID = document.activeSequenceID
        let newID = try document.create(title: "Second", canvasWidth: 1080, canvasHeight: 1920)
        var edit = document.activeProject
        let newSource = MediaAsset(filename: "new.mov", kind: .video, durationTicks: 1000)
        edit.assets.append(newSource); edit.clips = [Clip(assetID: newSource.id, sourceDurationTicks: 900)]
        try document.commitActive(edit, expectedSequenceID: newID)
        try document.select(originalID)
        XCTAssertEqual(document.activeProject.assets.count, 2)
        XCTAssertEqual(document.activeProject.clips.count, 2)
        try document.remove(newID)
        XCTAssertEqual(document.assets.count, 2)
    }
}

extension ProjectDocumentTests {
    func testDocumentHistoryRestoresBothSequencesAndKeepsCurrentView() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let first = document.activeSequenceID
        let second = try document.duplicate(first, title: "Alt")
        var history = try ProjectDocumentHistory(document)
        try history.edit { value in
            var edit = value.activeProject
            try edit.delete(clipID: edit.clips[0].id)
            try value.commitActive(edit, expectedSequenceID: second)
        }
        try history.select(first)
        XCTAssertEqual(history.current.activeProject, original)
        XCTAssertEqual(history.undoImpact, .sequence(id: second, title: "Alt"))
        history.undo()
        XCTAssertEqual(history.current.activeSequenceID, first)
        XCTAssertEqual(history.current.activeProject, original)
        XCTAssertEqual(try history.current.project(sequenceID: second).clips.count, 2)
        XCTAssertEqual(history.redoImpact, .sequence(id: second, title: "Alt"))
        history.redo()
        XCTAssertEqual(history.current.activeSequenceID, first)
        XCTAssertEqual(history.current.activeProject, original)
        XCTAssertEqual(try history.current.project(sequenceID: second).clips.count, 1)
    }

    func testBatchBookmarksStayOnExactHistoryEdgeAcrossSequenceSwitch() throws {
        let original=try fixture()
        var document=try ProjectDocument(legacy:original)
        let first=document.activeSequenceID
        let second=try document.duplicate(first,title:"Alt")
        let current=document.activeProject
        let selection=TimelineSelection(ids:Set(current.clips.map(\.id)),primaryID:current.clips[0].id,playheadTick:0)
        let plan=try TimelineBatchEditPlan(project:current,selection:selection,action:.duplicate)
        var history=try ProjectDocumentHistory(document)
        let bookmark=ProjectDocumentHistory.BatchBookmark(sequenceID:second,before:plan.before,after:plan.after)
        try history.edit(batch:bookmark){try $0.commitActive(plan.projectAfter,expectedSequenceID:second)}
        XCTAssertEqual(history.undoBatch?.sequenceID,second)
        XCTAssertEqual(history.undoBatch?.before.ids,plan.before.ids)
        try history.select(first)
        history.undo()
        XCTAssertEqual(history.current.activeSequenceID,first)
        XCTAssertEqual(history.current.activeProject,original)
        XCTAssertEqual(history.redoBatch?.sequenceID,second)
        XCTAssertEqual(history.redoBatch?.after.ids,plan.after.ids)
        history.redo()
        XCTAssertEqual(history.current.activeProject,original)
        XCTAssertEqual(try history.current.project(sequenceID:second),plan.projectAfter)
        try history.edit { value in
            var edit=value.activeProject;edit.canvasWidth=640
            try value.commitActive(edit,expectedSequenceID:first)
        }
        XCTAssertNil(history.undoBatch)
        history.undo()
        XCTAssertEqual(history.undoBatch?.sequenceID,second)
        XCTAssertNil(history.redoBatch)
    }

    func testHistoryImpactIncludesEverySequenceReferencingChangedSharedMedia() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let first = document.activeSequenceID
        let second = try document.duplicate(first, title: "Alt")
        var history = try ProjectDocumentHistory(document)
        try history.edit { value in
            var edit = value.activeProject
            edit.assets[0].captionCues = [CaptionCue(startTicks: 0, durationTicks: 100, text: "Shared")]
            try value.commitActive(edit, expectedSequenceID: second)
        }
        try history.select(first)
        XCTAssertEqual(history.undoImpact, .sequences(count: 2))
        history.undo()
        XCTAssertEqual(history.current.activeProject, original)
        XCTAssertEqual(history.redoImpact, .sequences(count: 2))
    }

    func testPortableDocumentRemapPreservesEverySequenceAndLegacyIsStillReadable() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let first = document.activeSequenceID
        let second = try document.duplicate(first, title: "Alt")
        let oldID = original.assets[0].id, newID = UUID()
        let manifest = try PortableDraftManifest(title: "Whole project", document: document,
                                                 originals: [.init(id: oldID, byteCount: 123)])
        let bytes = try manifest.encoded()
        XCTAssertEqual(try PortableDraftManifest.decode(bytes), manifest)
        XCTAssertThrowsError(try manifest.remappingAssets([oldID: newID]))
        let restored = try manifest.remappingDocument([oldID: newID])
        XCTAssertEqual(restored.activeSequenceID, second)
        XCTAssertEqual(restored.assets.count, 1)
        XCTAssertEqual(restored.assets[0].id, newID)
        for id in [first, second] {
            let edit = try restored.project(sequenceID: id)
            XCTAssertTrue(edit.clips.allSatisfy { $0.assetID == newID })
            XCTAssertEqual(edit.transitions, try document.project(sequenceID: id).transitions)
        }
        let legacy = try PortableDraftManifest(title: "Old project", project: original,
                                               originals: [.init(id: oldID, byteCount: 123)])
        let legacyRestored = try legacy.remappingDocument([oldID: newID])
        XCTAssertEqual(legacyRestored.sequences.count, 1)
        XCTAssertEqual(legacyRestored.assets[0].id, newID)
    }
}

extension ProjectDocumentTests {
    func testReuseCatalogSourceWithOneMoreClipAndNoFileIdentityChange() throws {
        let original = try fixture()
        var document = try ProjectDocument(legacy: original)
        let first = document.activeSequenceID
        let second = try document.create(title: "Reuse", canvasWidth: 320, canvasHeight: 180)
        var edit = document.activeProject
        let sourceID = original.assets[0].id
        let clipID = try edit.appendExistingAsset(sourceID)
        XCTAssertEqual(edit.assets, original.assets)
        XCTAssertEqual(edit.clips.first?.id, clipID)
        try document.commitActive(edit, expectedSequenceID: second)
        XCTAssertEqual(try document.project(sequenceID: first), original)
        XCTAssertEqual(document.assets.count, 1)
        let a = try BackgroundExportSnapshot(projectKey: "same-project", project: edit, sequenceID: second)
        XCTAssertTrue(a.matches(projectKey: "same-project", project: edit, sequenceID: second))
        XCTAssertFalse(a.matches(projectKey: "same-project", project: edit, sequenceID: first))
    }
}
