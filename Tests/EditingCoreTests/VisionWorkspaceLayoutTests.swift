// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class VisionWorkspaceLayoutTests: XCTestCase {
    func testModeIsOptInAndIndependentOfProject() throws {
        XCTAssertEqual(VisionInterfaceMode.read(nil), .og)
        XCTAssertEqual(VisionInterfaceMode.read("old"), .og)
        XCTAssertEqual(VisionInterfaceMode.read("og"), .og)
        XCTAssertEqual(VisionInterfaceMode.read("vision"), .vision)
        let asset = MediaAsset(filename: "owned.mov", kind: .video, durationTicks: 1200)
        let project = Project(assets: [asset], clips: [Clip(assetID: asset.id, sourceDurationTicks: 1200)])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let before = try encoder.encode(project)
        for mode in VisionInterfaceMode.allCases {
            XCTAssertEqual(VisionInterfaceMode.read(mode.rawValue), mode)
            XCTAssertEqual(try encoder.encode(project), before)
        }
    }

    func testWideRegionsHaveReferenceRelationshipsAndNeverOverlap() throws {
        for (width,height) in [(808.0,393.0),(896,414),(1024,600),(1180,800)] {
            for surface in [VisionSurface.edit,.director,.color,.velocity] {
                let layout = VisionWorkspaceLayout.make(surface:surface,width:width,height:height,accessibility:false)
                XCTAssertEqual(layout.flow,.wide)
                XCTAssertEqual(Set(layout.regions.keys),Set(surface.order))
                let header = try XCTUnwrap(layout.regions[.header])
                let preview = try XCTUnwrap(layout.regions[.preview])
                let inspector = try XCTUnwrap(layout.regions[.inspector])
                let timeline = try XCTUnwrap(layout.regions[.timeline])
                let commands = try XCTUnwrap(layout.regions[.commands])
                XCTAssertEqual(preview.y,inspector.y)
                XCTAssertGreaterThan(inspector.x,preview.x)
                XCTAssertLessThan(header.maxY,preview.y)
                XCTAssertLessThan(timeline.maxY,commands.y)
                XCTAssertEqual(header.width,commands.width)
                let rects = Array(layout.regions.values)
                for (i,a) in rects.enumerated() {
                    XCTAssertGreaterThanOrEqual(a.width,44)
                    XCTAssertGreaterThanOrEqual(a.height,44)
                    XCTAssertLessThanOrEqual(a.maxX,width)
                    XCTAssertLessThanOrEqual(a.maxY,height)
                    for b in rects.dropFirst(i+1) { XCTAssertFalse(a.intersects(b)) }
                }
                if surface == .edit || surface == .velocity {
                    XCTAssertEqual(timeline.width,header.width)
                } else {
                    XCTAssertLessThan(timeline.maxX,inspector.x)
                }
            }
        }
    }

    func testVelocityInspectorFitsTwoNativeTouchControls() throws {
        for width in [700.0,808,896] {
            let plan=VisionWorkspaceLayout.make(surface:.velocity,width:width,height:393,accessibility:false)
            if plan.flow == .wide {
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(plan.regions[.inspector]).width,112)
            }
        }
        let portrait=VisionWorkspaceLayout.make(surface:.velocity,width:414,height:896,accessibility:false)
        XCTAssertEqual(portrait.flow,.stacked)
    }

    func testCompactAndAccessibilityUseScrollableOrderNotCompressedHitAreas() {
        for surface in VisionSurface.allCases {
            for (w,h,ax) in [(414.0,896.0,false),(700,300,false),(896,414,true),
                             (Double.nan,500,false),(900,Double.infinity,false)] {
                let plan = VisionWorkspaceLayout.make(surface:surface,width:w,height:h,accessibility:ax)
                XCTAssertEqual(plan.flow,.stacked)
                XCTAssertTrue(plan.regions.isEmpty)
                XCTAssertEqual(Set(plan.order).count,plan.order.count)
            }
        }
        XCTAssertEqual(VisionWorkspaceLayout.make(surface:.captions,width:900,height:414,accessibility:false).flow,.stacked)
        XCTAssertEqual(VisionWorkspaceLayout.make(surface:.library,width:900,height:414,accessibility:false).flow,.stacked)
    }
    func testModePersistsWithoutOverwritingOGAppearanceOrWorkspacePreferences() throws {
        let suite = "VisionWorkspaceLayoutTests."+UUID().uuidString
        let first = try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { first.removePersistentDomain(forName:suite) }
        first.set("cuteAngel",forKey:"angel.appearance.v1")
        first.set(0.61,forKey:"angel.workspace.landscapeSplit.v1")
        XCTAssertEqual(VisionInterfaceMode.read(first.string(forKey:VisionInterfaceMode.storageKey)),.og)
        first.set(VisionInterfaceMode.vision.rawValue,forKey:VisionInterfaceMode.storageKey)
        let reopened = try XCTUnwrap(UserDefaults(suiteName:suite))
        XCTAssertEqual(VisionInterfaceMode.read(reopened.string(forKey:VisionInterfaceMode.storageKey)),.vision)
        XCTAssertEqual(reopened.string(forKey:"angel.appearance.v1"),"cuteAngel")
        XCTAssertEqual(reopened.double(forKey:"angel.workspace.landscapeSplit.v1"),0.61,accuracy:0.0001)
        reopened.set(VisionInterfaceMode.og.rawValue,forKey:VisionInterfaceMode.storageKey)
        XCTAssertEqual(VisionInterfaceMode.read(first.string(forKey:VisionInterfaceMode.storageKey)),.og)
        XCTAssertEqual(first.string(forKey:"angel.appearance.v1"),"cuteAngel")
    }

    func testModePreferenceDoesNotModifyMultiSequenceDocumentOrHistory() throws {
        let suite="VisionWorkspaceLayoutTests.document."+UUID().uuidString
        let preferences=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { preferences.removePersistentDomain(forName:suite) }
        let asset=MediaAsset(filename:"owned.mov",kind:.video,durationTicks:1200)
        let project=Project(assets:[asset],clips:[Clip(assetID:asset.id,sourceDurationTicks:600)])
        var document=try ProjectDocument(legacy:project)
        let original=document.activeSequenceID
        let alternative=try document.duplicate(original,title:"Alternative")
        var history=try ProjectDocumentHistory(document)
        try history.edit { value in
            var edit=value.activeProject
            try edit.delete(clipID:edit.clips[0].id)
            try value.commitActive(edit,expectedSequenceID:alternative)
        }
        try history.select(original)
        let encoder=JSONEncoder();encoder.outputFormatting = .sortedKeys
        let snapshot=try encoder.encode(history.current)
        let impact=history.undoImpact
        for mode in [VisionInterfaceMode.og,.vision,.og] {
            preferences.set(mode.rawValue,forKey:VisionInterfaceMode.storageKey)
            XCTAssertEqual(VisionInterfaceMode.read(preferences.string(forKey:VisionInterfaceMode.storageKey)),mode)
            XCTAssertEqual(try encoder.encode(history.current),snapshot)
            XCTAssertEqual(history.current.activeSequenceID,original)
            XCTAssertEqual(history.undoImpact,impact)
        }
        history.undo()
        XCTAssertEqual(history.current.activeSequenceID,original)
        XCTAssertEqual(try history.current.project(sequenceID:alternative).clips.count,1)
        history.redo()
        XCTAssertEqual(try encoder.encode(history.current),snapshot)
    }

}
