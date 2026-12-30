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


extension QuickPhotoRecipeTests {
    func testScanTicketRejectsCropEditUndoAndRedoABA() throws {
        var document = MarkupDocument()
        let crop = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        let ticket = document.scanStamp
        document.setCrop(crop)
        document.undo()
        XCTAssertNil(document.crop) // value-only comparison accepts this stale result
        XCTAssertFalse(document.scanStamp.permitsCrop(from: ticket))
        XCTAssertFalse(document.scanStamp.permitsSubjectFit(from: ticket))
        XCTAssertTrue(document.scanStamp.permitsCutout(from: ticket))
        let undone = document.scanStamp
        document.redo()
        XCTAssertFalse(document.scanStamp.permitsCrop(from: undone))
        let cropped = document.scanStamp
        document.setCrop(crop)
        XCTAssertEqual(document.scanStamp, cropped) // no-op does not invalidate
    }

    func testScanTicketRejectsCutoutEditUndoButAllowsIndependentInk() throws {
        var document = MarkupDocument()
        let ticket = document.scanStamp
        document.setCutout(.stickerMedium)
        document.undo()
        XCTAssertNil(document.cutout)
        XCTAssertFalse(document.scanStamp.permitsCutout(from: ticket))
        XCTAssertFalse(document.scanStamp.permitsSubjectFit(from: ticket))
        XCTAssertTrue(document.scanStamp.permitsCrop(from: ticket))
        let undone = document.scanStamp
        document.redo()
        XCTAssertFalse(document.scanStamp.permitsCutout(from: undone))
        let stable = document.scanStamp
        let a = try XCTUnwrap(MarkupPoint(x: 0.3, y: 0.4))
        let b = try XCTUnwrap(MarkupPoint(x: 0.6, y: 0.7))
        let line = try XCTUnwrap(MarkupStroke(kind: .line, points: [a,b], color: .white, width: 0.02))
        XCTAssertTrue(document.add(line))
        document.rotate(by: 1)
        document.undo()
        XCTAssertEqual(document.scanStamp, stable)
        XCTAssertTrue(document.scanStamp.permitsSubjectFit(from: stable))
    }
}


extension QuickPhotoRecipeTests {
    func testReviewRailUsesRenderedRecipeNotUndoHistory() throws {
        var document = MarkupDocument()
        let crop = try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8))
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: nil, editedOriginal: false), .untouched)
        document.setCrop(crop)
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: nil, editedOriginal: false), .pending)
        let saved = document
        document.setCutout(.stickerThin)
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: saved, editedOriginal: false), .pending)
        document.undo()
        XCTAssertNotEqual(document.scanStamp, saved.scanStamp)
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: saved, editedOriginal: false), .saved)
        document.undo()
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: saved, editedOriginal: false), .untouched)
        XCTAssertEqual(QuickPhotoReviewStatus.read(document: document, saved: saved, editedOriginal: true), .saved)
    }

    func testBatchOutputDerivesFromOnlyPendingRecipes() throws {
        var crop = MarkupDocument()
        crop.setCrop(try XCTUnwrap(UnitRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8)))
        var cutout = MarkupDocument()
        cutout.setCutout(.transparent)
        XCTAssertEqual(MarkupOutputMode.batch(for:.editOriginal,allowsOriginals:true,documents:[crop]),.editOriginal)
        XCTAssertEqual(MarkupOutputMode.batch(for:.editOriginal,allowsOriginals:true,documents:[crop,cutout]),.copies)
        XCTAssertEqual(MarkupOutputMode.batch(for:.editOriginal,allowsOriginals:true,documents:[cutout,crop]),.copies)
        XCTAssertEqual(MarkupOutputMode.batch(for:.copies,allowsOriginals:true,documents:[crop]),.copies)
        XCTAssertEqual(MarkupOutputMode.batch(for:.editOriginal,allowsOriginals:false,documents:[crop]),.copies)
        XCTAssertEqual(MarkupOutputMode.batch(for:.editOriginal,allowsOriginals:true,documents:[]),.copies)
    }
}


extension QuickPhotoRecipeTests {
    func testDifferentSubjectsAreDifferentOutputsAndUndoRestoresTarget() throws {
        let left = QuickPhotoSubject.point(try XCTUnwrap(MarkupPoint(x:0.2,y:0.65)))
        let right = QuickPhotoSubject.point(try XCTUnwrap(MarkupPoint(x:0.8,y:0.32)))
        var doc = MarkupDocument()
        doc.setCutout(.transparent,subject:left)
        let saved=doc
        let stamp=doc.scanStamp
        doc.setCutout(.transparent,subject:right)
        XCTAssertFalse(doc.sameOutput(as:saved))
        XCTAssertFalse(doc.scanStamp.permitsCutout(from:stamp))
        XCTAssertEqual(QuickPhotoReviewStatus.read(document:doc,saved:saved,editedOriginal:false),.pending)
        doc.undo()
        XCTAssertTrue(doc.sameOutput(as:saved))
        XCTAssertFalse(doc.scanStamp.permitsCutout(from:stamp))
        doc.redo()
        XCTAssertEqual(doc.subject,right)
        doc.setCutout(.stickerThin)
        XCTAssertEqual(doc.subject,right)
        doc.setCutout(nil)
        XCTAssertEqual(doc.subject,.all)
        doc.undo()
        XCTAssertEqual(doc.subject,right)
        doc.setCutout(.stickerThin,subject:.all)
        XCTAssertEqual(doc.subject,.all)
        doc.undo()
        XCTAssertEqual(doc.subject,right)
    }

    func testNoOpSelectionAndImmutableHistoryAcrossUnrelatedEdits() throws {
        let point = QuickPhotoSubject.point(try XCTUnwrap(MarkupPoint(x:0.22,y:0.47)))
        var doc = MarkupDocument()
        doc.setCutout(nil,subject:point)
        XCTAssertFalse(doc.hasEdits)
        XCTAssertFalse(doc.canUndo)
        doc.setCutout(.stickerStrong,subject:point)
        let ticket=doc.scanStamp
        doc.setCutout(.stickerStrong,subject:point)
        XCTAssertEqual(doc.scanStamp,ticket)
        doc.rotate(by:1)
        XCTAssertEqual(doc.subject,point)
        XCTAssertTrue(doc.scanStamp.permitsCutout(from:ticket))
        doc.undo(); doc.undo()
        XCTAssertNil(doc.cutout)
        XCTAssertEqual(doc.subject,.all)
    }
}

extension QuickPhotoRecipeTests {
    func testCopyBatchPinsRecipesAndDrainsOnlyCurrentPublicationOnStop() throws {
        var current = MarkupDocument()
        current.setCutout(.transparent)
        let old=current
        var batch=try XCTUnwrap(QuickPhotoCopyBatch(items:[
            .init(index:2,document:old),.init(index:0,document:old),.init(index:1,document:old)
        ]))
        let first=try XCTUnwrap(batch.beginNext())
        XCTAssertEqual(first.index,2)
        XCTAssertNil(batch.beginNext())
        current.setCutout(.stickerStrong)
        XCTAssertNil(batch.accepted(index:0))
        batch.requestStop()
        let receipt=try XCTUnwrap(batch.accepted(index:2))
        XCTAssertTrue(receipt.document.sameOutput(as:old))
        XCTAssertEqual(QuickPhotoReviewStatus.read(document:current,saved:receipt.document,editedOriginal:false),.pending)
        XCTAssertEqual(batch.completed,1)
        XCTAssertNil(batch.accepted(index:2))
        XCTAssertNil(batch.beginNext())
    }

    func testCopyBatchRejectsDuplicatesEmptyAndWrongReceipts() throws {
        var doc=MarkupDocument();doc.rotate(by:1)
        XCTAssertNil(QuickPhotoCopyBatch(items:[]))
        XCTAssertNil(QuickPhotoCopyBatch(items:[.init(index:0,document:doc),.init(index:0,document:doc)]))
        XCTAssertNil(QuickPhotoCopyBatch(items:[.init(index:10,document:doc)]))
        XCTAssertNil(QuickPhotoCopyBatch(items:[.init(index:0,document:MarkupDocument())]))
        var batch=try XCTUnwrap(QuickPhotoCopyBatch(items:[.init(index:5,document:doc),.init(index:3,document:doc)]))
        XCTAssertEqual(batch.beginNext()?.index,5)
        batch.fail(index:3)
        XCTAssertFalse(batch.failed)
        XCTAssertEqual(batch.accepted(index:5)?.index,5)
        XCTAssertEqual(batch.beginNext()?.index,3)
        batch.fail(index:3)
        XCTAssertTrue(batch.failed)
        XCTAssertEqual(batch.completed,1)
        XCTAssertNil(batch.beginNext())
        XCTAssertNil(batch.accepted(index:3))
    }
}

extension QuickPhotoRecipeTests {
    func testCompareOriginalIsReadOnlyAndBoundToTheCurrentSource() throws {
        let first = UUID(), second = UUID()
        var edited = MarkupDocument()
        edited.setCrop(try XCTUnwrap(UnitRegion(x:0.1,y:0.2,width:0.7,height:0.6)))
        edited.rotate(by:1)
        edited.setCutout(.stickerMedium,subject:.point(try XCTUnwrap(MarkupPoint(x:0.3,y:0.6))))
        let stroke = try XCTUnwrap(MarkupStroke(kind:.line,
            points:[try XCTUnwrap(MarkupPoint(x:0.2,y:0.3)),try XCTUnwrap(MarkupPoint(x:0.4,y:0.5))],
            color:.white,width:0.02))
        XCTAssertTrue(edited.add(stroke))
        let pinned = edited
        var comparison = QuickPhotoComparison()
        XCTAssertTrue(comparison.toggle(source:first,hasEdits:edited.hasEdits))
        let unedited = try XCTUnwrap(comparison.originalRecipe(for:first))
        XCTAssertFalse(unedited.hasEdits)
        XCTAssertFalse(unedited.canUndo)
        XCTAssertEqual(edited,pinned)
        XCTAssertNil(comparison.originalRecipe(for:second))
        XCTAssertEqual(QuickPhotoReviewStatus.read(document:edited,saved:nil,editedOriginal:false),.pending)
        XCTAssertFalse(comparison.toggle(source:first,hasEdits:true))
        XCTAssertNil(comparison.originalRecipe(for:first))
        XCTAssertTrue(comparison.toggle(source:first,hasEdits:true))
        comparison.end()
        XCTAssertNil(comparison.originalRecipe(for:first))
        XCTAssertFalse(comparison.toggle(source:second,hasEdits:false))
        XCTAssertEqual(edited,pinned)
        edited.undo()
        XCTAssertTrue(edited.strokes.isEmpty)
    }
}
