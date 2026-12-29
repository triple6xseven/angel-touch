#if DEBUG
// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import EditingCore

@MainActor
enum QuickPhotoQualification {
    private struct Failure: LocalizedError { let errorDescription: String? }
    static func qualify() async throws -> String {
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("Angel-Quick-Photo-Proof-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:folder)}
        let source=folder.appendingPathComponent("source.png")
        guard let ctx=CGContext(data:nil,width:400,height:300,bitsPerComponent:8,bytesPerRow:1600,
            space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else {throw Failure(errorDescription:"Could not create fixture.")}
        ctx.setFillColor(red:0,green:0,blue:0,alpha:1);ctx.fill(CGRect(x:0,y:0,width:400,height:300))
        ctx.setFillColor(red:0.21,green:0.48,blue:0.76,alpha:1);ctx.fill(CGRect(x:20,y:20,width:360,height:260))
        guard let input=ctx.makeImage() else {throw Failure(errorDescription:"Fixture missing.")}
        try PhotoRenderer().writePNG(input,to:source)
        let original=try Data(contentsOf:source)
        let lab=MarkupLab()
        var doc=MarkupDocument()
        guard let crop=try await lab.border(source),let a=MarkupPoint(x:0.4,y:0.5),
              let b=MarkupPoint(x:0.6,y:0.5),
              let line=MarkupStroke(kind:.line,points:[a,b],color:.pink,width:0.025)
        else {throw Failure(errorDescription:"Could not detect known black margin.")}
        doc.setCrop(crop);doc.add(line);doc.setCutout(.transparent)
        // The production exporter must refuse to render an unmasked original
        // when a selected cutout lacks its source-owned matte.
        var refused=false
        do {
            let unexpected=try await lab.export(source,document:doc)
            try? fm.removeItem(at:unexpected.deletingLastPathComponent())
        } catch {refused=true}
        guard refused else {throw Failure(errorDescription:"Missing matte fell back to original.")}
        let extent=CGRect(x:0,y:0,width:400,height:300)
        let known=CIImage(color:.white).cropped(to:CGRect(x:100,y:60,width:200,height:120))
            .composited(over:CIImage(color:.black).cropped(to:extent))
        // The synthetic matte exercises the REAL shared raster, caching and
        // encoded PNG path, not recognition quality of a living subject.
        try await lab.seedCutoutForQualification(known,url:source)
        let clearURL=try await lab.export(source,document:doc)
        defer {try? fm.removeItem(at:clearURL.deletingLastPathComponent())}
        doc.setCutout(.stickerStrong)
        guard let size=EditingSize(width:400,height:300) else {throw Failure(errorDescription:"Invalid fixture size.")}
        let suggested=try await lab.subjectFrame(source,size:size,style:.stickerStrong)
        var fitted=MarkupDocument();fitted.setCrop(suggested)
        guard fitted.cropRect(width:400,height:300)==PixelRect(x:86,y:106,width:228,height:148) else {
            throw Failure(errorDescription:"Subject fit did not preserve asymmetric matte support.")
        }
        let stickerURL=try await lab.export(source,document:doc)
        defer {try? fm.removeItem(at:stickerURL.deletingLastPathComponent())}
        func read(_ url:URL)throws->CGImage {
            guard let decoder=CGImageSourceCreateWithURL(url as CFURL,nil),
                  let image=CGImageSourceCreateImageAtIndex(decoder,0,nil)
            else {throw Failure(errorDescription:"Missing actual PNG.")}
            return image
        }
        func pixel(_ image:CGImage,_ x:Int,_ y:Int)throws->[Int] {
            guard let crop=image.cropping(to:CGRect(x:x,y:y,width:1,height:1)),
                  let context=CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data=context.data?.assumingMemoryBound(to:UInt8.self)
            else {throw Failure(errorDescription:"Pixel read failed.")}
            context.draw(crop,in:CGRect(x:0,y:0,width:1,height:1))
            return withExtendedLifetime(context){[Int(data[0]),Int(data[1]),Int(data[2]),Int(data[3])]}
        }
        let clear=try read(clearURL),sticker=try read(stickerURL)
        let blank=try pixel(clear,78,130),rim=try pixel(sticker,78,130)
        let ink=try pixel(sticker,180,130),subject=try pixel(clear,180,180),far=try pixel(sticker,10,10)
        let upper=try pixel(clear,180,60) // asymmetry catches a flipped matte
        guard clear.width==360,clear.height==260,sticker.width==360,sticker.height==260,
              blank[3]<5, rim.allSatisfy({$0>180}), ink[0]>180,ink[2]>100,
              subject[2]>150,subject[3]>245,far[3]<5,upper[3]<5 else {
            throw Failure(errorDescription:"Quick photo pixels: blank \(blank), rim \(rim), ink \(ink), subject \(subject), far \(far), upper \(upper).")
        }
        doc.rotate(by:1)
        let rotatedURL=try await lab.export(source,document:doc)
        defer {try? fm.removeItem(at:rotatedURL.deletingLastPathComponent())}
        let rotated=try read(rotatedURL)
        guard rotated.width==260,rotated.height==360,try pixel(rotated,129,180)==ink,
              try Data(contentsOf:source)==original else {
            throw Failure(errorDescription:"Rotated quick edit geometry or source integrity failed.")
        }
        doc.undo();doc.undo()
        guard doc.cutout == .transparent,doc.quarterTurns==0,doc.crop==crop,doc.strokes==[line] else {
            throw Failure(errorDescription:"Mixed tool history did not restore the same recipe.")
        }
        // Two separate source-owned instances. Changing just the target
        // changes output, fit and Undo. A missing target must never fall
        // back to the all-subject matte. Use actual encoded PNGs, not an
        // assertion about the simulator's Vision model.
        guard let leftPoint=MarkupPoint(x:0.23,y:0.50),
              let rightPoint=MarkupPoint(x:0.77,y:0.50),
              let missingPoint=MarkupPoint(x:0.50,y:0.15) else {
            throw Failure(errorDescription:"Invalid subject targets.")
        }
        let left=QuickPhotoSubject.point(leftPoint),right=QuickPhotoSubject.point(rightPoint)
        let black=CIImage(color:.black).cropped(to:extent)
        try await lab.seedCutoutForQualification(CIImage(color:.white).cropped(to:CGRect(x:60,y:95,width:70,height:110)).composited(over:black),url:source,subject:left)
        try await lab.seedCutoutForQualification(CIImage(color:.white).cropped(to:CGRect(x:270,y:95,width:70,height:110)).composited(over:black),url:source,subject:right)
        var targets=MarkupDocument()
        targets.setCutout(.transparent,subject:left)
        let leftSaved=targets
        let leftURL=try await lab.export(source,document:targets)
        defer {try? fm.removeItem(at:leftURL.deletingLastPathComponent())}
        let leftImage=try read(leftURL)
        let leftFit=try await lab.subjectFrame(source,size:size,style:.transparent,subject:left)
        targets.setCutout(.transparent,subject:right)
        let rightURL=try await lab.export(source,document:targets)
        defer {try? fm.removeItem(at:rightURL.deletingLastPathComponent())}
        let rightImage=try read(rightURL)
        let rightFit=try await lab.subjectFrame(source,size:size,style:.transparent,subject:right)
        guard !targets.sameOutput(as:leftSaved), leftFit.x < rightFit.x,
              try pixel(leftImage,90,150)[3]>245,try pixel(leftImage,305,150)[3]<5,
              try pixel(rightImage,90,150)[3]<5,try pixel(rightImage,305,150)[3]>245 else {
            throw Failure(errorDescription:"Subject identity fell back to another matte.")
        }
        targets.undo()
        let undoURL=try await lab.export(source,document:targets)
        defer {try? fm.removeItem(at:undoURL.deletingLastPathComponent())}
        let undoImage=try read(undoURL)
        guard targets.sameOutput(as:leftSaved),try pixel(undoImage,90,150)==pixel(leftImage,90,150),
              try pixel(undoImage,305,150)==pixel(leftImage,305,150) else {
            throw Failure(errorDescription:"Undo did not restore the original target.")
        }
        targets.setCutout(.transparent,subject:.point(missingPoint))
        var missingRefused=false
        do {
            let unexpected=try await lab.export(source,document:targets)
            try? fm.removeItem(at:unexpected.deletingLastPathComponent())
        } catch {missingRefused=true}
        guard missingRefused,try Data(contentsOf:source)==original else {
            throw Failure(errorDescription:"Unknown target fell back or source changed.")
        }
        // The shipping copy queue takes the exact approved recipe values.
        // Change the visible document before encoding; acknowledge that
        // earlier snapshot and ensure the new edit is still pending.
        var edited=leftSaved
        guard var batch=QuickPhotoCopyBatch(items:[.init(index:0,document:edited),.init(index:1,document:edited)]),
              let first=batch.beginNext() else {throw Failure(errorDescription:"Invalid copy queue fixture.")}
        edited.setCutout(.transparent,subject:right)
        let queuedURL=try await lab.export(source,document:first.document)
        defer {try? fm.removeItem(at:queuedURL.deletingLastPathComponent())}
        let queuedImage=try read(queuedURL)
        batch.requestStop()
        guard let accepted=batch.accepted(index:0),batch.completed==1,batch.beginNext()==nil,
              try pixel(queuedImage,90,150)==pixel(leftImage,90,150),
              try pixel(queuedImage,305,150)==pixel(leftImage,305,150),
              QuickPhotoReviewStatus.read(document:edited,saved:accepted.document,editedOriginal:false) == .pending,
              try Data(contentsOf:source)==original else {
            throw Failure(errorDescription:"Queued copy changed with visible edits or stop admitted another item.")
        }
        let documents=try fm.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        for (src,name) in [(queuedURL,"Angel-quick-photo-queued.png"),(leftURL,"Angel-quick-photo-left.png"),(rightURL,"Angel-quick-photo-right.png"),(clearURL,"Angel-quick-photo-cutout.png"),(stickerURL,"Angel-quick-photo-sticker.png"),(rotatedURL,"Angel-quick-photo-rotated.png")] {
            let path=documents.appendingPathComponent(name);try? fm.removeItem(at:path);try fm.copyItem(at:src,to:path)
        }
        return "QUICK_PHOTO_V1: actual 400×300 source; 360×260 cutout and outline, 260×360 rotated; source-space ink, foreground, alpha, outline, mixed Undo, subject-fit margin and unchanged original verified. Missing matte refused. QUICK_PHOTO_TARGET_V1: two independent mattes, exact alpha, distinct subject fit and Undo, unknown target refused. QUICK_PHOTO_COPY_QUEUE_V1: actual pinned recipe PNG; edited current recipe remains pending; stop drains one receipt without admitting next. Synthetic matte, not Vision accuracy or Photos authorization claim."
    }
}
#endif
