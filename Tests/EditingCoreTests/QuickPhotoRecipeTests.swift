// SPDX-License-Identifier: MIT
import XCTest
@testable import EditingCore

final class QuickPhotoRecipeTests: XCTestCase {
    func testOneHistoryForCutoutBorderCropAndInk() throws {
        var document = MarkupDocument()
        let crop = try XCTUnwrap(UnitRegion(x: 0.10, y: 0.05, width: 0.80, height: 0.85))
        document.setCrop(crop)
        let a = try XCTUnwrap(MarkupPoint(x: 0.4, y: 0.5))
        let b = try XCTUnwrap(MarkupPoint(x: 0.5, y: 0.6))
        let stroke = try XCTUnwrap(MarkupStroke(kind: .line, points: [a,b], color: .mint, width: 0.02))
        XCTAssertTrue(document.add(stroke))
        let marked = document
        document.setCutout(.transparent)
        document.setCutout(.stickerMedium)
        document.rotate(by: 1)
        XCTAssertEqual(document.crop, crop)
        XCTAssertEqual(document.strokes, [stroke])
        XCTAssertEqual(document.cutout, .stickerMedium)
        let saved = document
        document.undo(); document.undo()
        XCTAssertEqual(document.cutout, .transparent)
        XCTAssertEqual(document.quarterTurns, 0)
        document.undo()
        XCTAssertTrue(document.sameOutput(as: marked))
        document.redo(); document.redo(); document.redo()
        XCTAssertTrue(document.sameOutput(as:saved))
    }

    func testCutoutAloneCountsAsEditAndClearingIsUndoable() {
        var edit = MarkupDocument()
        XCTAssertFalse(edit.hasEdits)
        edit.setCutout(.transparent)
        let saved = edit
        XCTAssertTrue(edit.hasEdits)
        edit.setCutout(.transparent) // no-op must not add another history entry
        edit.setCutout(nil)
        XCTAssertFalse(edit.hasEdits)
        XCTAssertFalse(edit.sameOutput(as:saved))
        edit.undo()
        XCTAssertTrue(edit.sameOutput(as:saved))
        edit.undo()
        XCTAssertFalse(edit.hasEdits)
        XCTAssertFalse(edit.canUndo)
        XCTAssertTrue(edit.canRedo)
        edit.setCutout(.stickerStrong)
        XCTAssertFalse(edit.canRedo)
        XCTAssertEqual(QuickPhotoCutout.allCases.map(\.outline), [0,0.30,0.65,1])
    }
}

extension QuickPhotoRecipeTests {
    func testSubjectFitUsesOutwardSampleMappingAndOutlineMargin() throws {
        let mask=try XCTUnwrap(EditingSize(width:101,height:79))
        let source=try XCTUnwrap(EditingSize(width:401,height:301))
        let support=PixelRect(x:17,y:11,width:57,height:45)
        let rect=try XCTUnwrap(QuickPhotoSubjectFit.rect(support:support,mask:mask,source:source,style:.stickerStrong))
        XCTAssertEqual(rect,PixelRect(x:53,y:27,width:255,height:201))
        let thin=try XCTUnwrap(QuickPhotoSubjectFit.rect(support:support,mask:mask,source:source,style:.transparent))
        XCTAssertGreaterThan(thin.x,rect.x);XCTAssertLessThan(thin.width,rect.width)
        XCTAssertNil(QuickPhotoSubjectFit.rect(support:PixelRect(x:99,y:10,width:3,height:8),mask:mask,source:source,style:.stickerMedium))
        let full=try XCTUnwrap(QuickPhotoSubjectFit.rect(support:PixelRect(x:0,y:0,width:101,height:79),mask:mask,source:source,style:.stickerStrong))
        XCTAssertEqual(full,PixelRect(x:0,y:0,width:401,height:301))
    }
}
