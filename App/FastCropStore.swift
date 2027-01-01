import Foundation
@preconcurrency import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// A bounded pair from the exact selected journal row; never write Photos.
struct FastCropReviewFrame: Sendable {
    let id:UUID
    let original:CGImage
    let cropped:CGImage?
}

/// Only one serial local raster is admitted at a time. Never modify or delete
/// the user-provided Photos asset; paths are derived from our own journal IDs.
actor FastCropStore {
    enum Issue: LocalizedError {
        case invalid, busy, unsupported, size, missing
        var errorDescription: String? {
            switch self {
            case .invalid: "The fast crop batch could not be verified."
            case .busy: "Finish or clear the previous crop batch first."
            case .unsupported: "Full-resolution border crop is unavailable for this image."
            case .size: "The selected images exceed the local batch size limit."
            case .missing: "A previously staged image is no longer available."
            }
        }
    }
    private let customRoot: URL?
    private var current: FastCropBatch?
    private let fm = FileManager.default
    init(root:URL?=nil) { customRoot=root }

    private func root() throws -> URL {
        var folder:URL
        if let customRoot { folder=customRoot }
        else { folder = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("AngelFastCrop",isDirectory:true) }
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        if customRoot == nil {
            var values=URLResourceValues()
            values.isExcludedFromBackup=true
            try folder.setResourceValues(values)
        }
        let info=try folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard info.isDirectory==true,info.isSymbolicLink==false else { throw Issue.invalid }
        return folder
    }
    private func journal() throws -> URL { try root().appendingPathComponent("batch-v1.json") }
    private func folder(_ batch:FastCropBatch)throws->URL { try root().appendingPathComponent(batch.id.uuidString,isDirectory:true) }
    private func input(_ item:UUID,_ batch:FastCropBatch)throws->URL { try folder(batch).appendingPathComponent(item.uuidString+".source") }
    private func output(_ item:UUID,_ batch:FastCropBatch)throws->URL { try folder(batch).appendingPathComponent(item.uuidString+".png") }

    private func save(_ value:FastCropBatch)throws {
        guard value.isValid() else { throw Issue.invalid }
        let bytes=try JSONEncoder().encode(value)
        guard bytes.count<=64*1024 else { throw Issue.invalid }
        try bytes.write(to:journal(),options:[.atomic,.completeFileProtection])
        current=value
    }

    /// Restore the journal but no photo pixels, names, thumbnails or previews.
    func restore()throws->FastCropBatch? {
        if let current { return current }
        let path=try journal()
        guard fm.fileExists(atPath:path.path) else { return nil }
        let info=try path.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true,info.isSymbolicLink==false,let size=info.fileSize,size<=64*1024 else { throw Issue.invalid }
        var batch=try JSONDecoder().decode(FastCropBatch.self,from:Data(contentsOf:path))
        batch.recoverInterruptedSave()
        try batch.recoverMovedSources(in:folder(batch))
        batch.loseUnavailableProviders()
        try save(batch)
        return batch
    }

    func create(count:Int)throws->FastCropBatch {
        guard try restore()==nil,let batch=FastCropBatch(count:count) else { throw Issue.busy }
        let directory=try folder(batch)
        try fm.createDirectory(at:directory,withIntermediateDirectories:false)
        do { try save(batch); return batch }
        catch { try? fm.removeItem(at:directory); throw error }
    }

    func replaceMissing(count: Int, expected: FastCropBatch)throws->(FastCropBatch,[UUID]) {
        guard var batch=current,batch==expected,
              let ids=batch.replaceMissingSources(count:count) else { throw Issue.invalid }
        try save(batch)
        return (batch,ids)
    }

    func stage(_ id:UUID, source:URL)throws->FastCropBatch {
        try Task.checkCancellation()
        guard var batch=current else { throw Issue.invalid }
        let info=try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard source.isFileURL,info.isRegularFile==true,info.isSymbolicLink==false,
              let size=info.fileSize, batch.markStaged(id,bytes:Int64(size)) else { throw Issue.size }
        let dest=try input(id,batch)
        let scratch=dest.appendingPathExtension("pending")
        guard !fm.fileExists(atPath:dest.path),!fm.fileExists(atPath:scratch.path) else { throw Issue.invalid }
        defer { try? fm.removeItem(at:scratch) }
        try fm.copyItem(at:source,to:scratch)
        let copied=try scratch.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard copied.isRegularFile==true,copied.isSymbolicLink==false,copied.fileSize==size else { throw Issue.invalid }
        try Task.checkCancellation()
        try fm.moveItem(at:scratch,to:dest)
        do { try save(batch); return batch }
        catch { try? fm.removeItem(at:dest); throw error }
    }

    func fail(_ id:UUID)throws->FastCropBatch {
        guard var batch=current,batch.markFailed(id) else { throw Issue.invalid }
        try save(batch);return batch
    }

    /// Render exactly the detected upright source box. No auto crop when the
    /// decoder resized the image or a border cannot be demonstrated.
    func process(_ id:UUID)throws->FastCropBatch {
        try Task.checkCancellation()
        guard var batch=current,batch.stagedIDs.contains(id) else { throw Issue.invalid }
        let source=try input(id,batch), dest=try output(id,batch)
        if fm.fileExists(atPath:dest.path) {
            // Previous process may have been killed between moving our own
            // PNG and committing its journal. This is not a Photos original.
            let info=try dest.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard info.isRegularFile==true,info.isSymbolicLink==false else { throw Issue.invalid }
            try fm.removeItem(at:dest)
        }
        guard fm.fileExists(atPath:source.path) else { throw Issue.missing }
        let rendered:Bool = try autoreleasepool {
            let (image,result)=try MediaAnalysis.exactStillBorderCrop(source)
            try Task.checkCancellation()
            guard result.didCrop,let rect=result.rect else { return false }
            guard let crop=image.cropping(to:CGRect(x:rect.x,y:rect.y,width:rect.width,height:rect.height)),
                  crop.width==rect.width,crop.height==rect.height,
                  batch.markCropped(id,rect:rect,width:image.width,height:image.height) else { throw Issue.unsupported }
            let scratch=dest.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".png")
            defer { try? fm.removeItem(at:scratch) }
            guard let writer=CGImageDestinationCreateWithURL(scratch as CFURL,UTType.png.identifier as CFString,1,nil)
            else { throw Issue.unsupported }
            CGImageDestinationAddImage(writer,crop,nil)
            guard CGImageDestinationFinalize(writer),
                  let check=CGImageSourceCreateWithURL(scratch as CFURL,nil),
                  let props=CGImageSourceCopyPropertiesAtIndex(check,0,nil) as? [CFString:Any],
                  (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue==rect.width,
                  (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue==rect.height else { throw Issue.unsupported }
            let outputBytes=try scratch.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            let existing=try publicFiles().values.reduce(Int64(0)) { total,url in
                let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                return total+Int64(size)
            }
            guard outputBytes>0,outputBytes<=FastCropBatch.maximumItemBytes,
                  existing<=FastCropBatch.maximumSourceBytes-Int64(outputBytes) else { throw Issue.size }
            try Task.checkCancellation()
            try fm.moveItem(at:scratch,to:dest)
            return true
        }
        if !rendered { guard batch.markNoBorder(id) else { throw Issue.invalid } }
        do { try save(batch);return batch }
        catch { if rendered { try? fm.removeItem(at:dest) };throw error }
    }

    func publicFiles()throws->[UUID:URL] {
        guard let batch=current else { return [:] }
        var result:[UUID:URL]=[:]
        for item in batch.items where [.cropped,.saving,.saved,.saveUnknown].contains(item.phase) {
            let u=try output(item.id,batch)
            if let info=try? u.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
               info.isRegularFile==true,info.isSymbolicLink==false { result[item.id]=u }
        }
        return result
    }

    func sourceFile(_ item:UUID)throws->URL? {
        guard let batch=current,batch.items.contains(where:{$0.id==item && $0.bytes>0}) else { return nil }
        let u=try input(item,batch)
        guard let info=try? u.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]),
              info.isRegularFile==true,info.isSymbolicLink==false else { return nil }
        return u
    }

    /// One image pair on the same actor as staging/processing. Only the
    /// currently admitted journal can authorize these owned local paths.
    func review(_ id:UUID,expected:FastCropBatch)throws->FastCropReviewFrame {
        try Task.checkCancellation()
        guard let batch=current,batch==expected,batch.reviewableIDs.contains(id),
              let item=batch.items.first(where:{$0.id==id}),let source=try sourceFile(id) else { throw Issue.invalid }
        let bytes=try source.resourceValues(forKeys:[.fileSizeKey]).fileSize
        guard let bytes,Int64(bytes)==item.bytes else { throw Issue.invalid }
        return try autoreleasepool {
            let before=try reviewThumbnail(source,expectedWidth:item.sourceWidth,expectedHeight:item.sourceHeight)
            var after:CGImage?
            if let rect=item.crop {
                guard let output=try publicFiles()[id] else { throw Issue.missing }
                after=try reviewThumbnail(output,expectedWidth:rect.width,expectedHeight:rect.height)
            }
            try Task.checkCancellation()
            return FastCropReviewFrame(id:id,original:before,cropped:after)
        }
    }

    private func reviewThumbnail(_ url:URL,expectedWidth:Int?,expectedHeight:Int?)throws->CGImage {
        try Task.checkCancellation()
        let info=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true,info.isSymbolicLink==false,let count=info.fileSize,
              count>0,Int64(count)<=FastCropBatch.maximumItemBytes,
              let source=CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),
              CGImageSourceGetCount(source)>0 else { throw Issue.missing }
        // Match MediaAnalysis.exactStillBorderCrop's source index. A multi-
        // image container must not review a different primary frame.
        let index=0
        if let expectedWidth,let expectedHeight {
            guard let props=CGImageSourceCopyPropertiesAtIndex(source,index,nil) as? [CFString:Any],
                  let width=props[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height=props[kCGImagePropertyPixelHeight] as? NSNumber else { throw Issue.invalid }
            let turn=(props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            guard (1...8).contains(turn),
                  (turn>=5 ? height.intValue : width.intValue)==expectedWidth,
                  (turn>=5 ? width.intValue : height.intValue)==expectedHeight else { throw Issue.invalid }
        }
        let limit=960
        let options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,
            kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:limit,
            kCGImageSourceShouldCacheImmediately:true]
        guard let image=CGImageSourceCreateThumbnailAtIndex(source,index,options as CFDictionary),
              image.width>0,image.height>0,max(image.width,image.height)<=limit else { throw Issue.unsupported }
        try Task.checkCancellation()
        return image
    }

    func prepareOriginalEdit(_ mapping:[UUID:String])throws->(FastCropBatch,[FastCropOriginalFile]) {
        guard var batch=current else { throw Issue.invalid }
        let ids=batch.readyIDs.filter { mapping[$0] != nil }
        guard ids.count==mapping.count,FastCropOriginalGuard.validBatch(ids.compactMap{mapping[$0]}) else { throw Issue.unsupported }
        let outputs=try publicFiles()
        var files:[FastCropOriginalFile]=[]
        for id in ids {
            guard let item=batch.items.first(where:{$0.id==id}),let assetID=mapping[id],
                  let source=try sourceFile(id),let cropped=outputs[id],
                  let width=item.sourceWidth,let height=item.sourceHeight,let rect=item.crop else { throw Issue.missing }
            files.append(.init(queueID:id,assetID:assetID,sourceURL:source,croppedURL:cropped,width:width,height:height,crop:rect))
        }
        guard batch.beginSaving(ids) else { throw Issue.invalid }
        try save(batch)
        return (batch,files)
    }

    func prepareSave(_ admission:FastCropCopyAdmission)throws->(FastCropBatch,[UUID],[URL]) {
        try Task.checkCancellation()
        guard let current,let marked=admission.admittedBatch(current:current) else { throw Issue.invalid }
        let ids=admission.ids,files=try publicFiles()
        let urls=ids.compactMap{files[$0]}
        guard urls.count==ids.count else { throw Issue.missing }
        try Task.checkCancellation()
        try save(marked)
        return (marked,ids,urls)
    }

    func finishSave(_ ids:[UUID],success:Bool)throws->FastCropBatch {
        guard var batch=current,batch.finishSaving(ids,success:success) else { throw Issue.invalid }
        try save(batch);return batch
    }

    func clear()throws {
        guard let batch=current else { return }
        let directory=try folder(batch), path=try journal()
        // Remove the persisted journal before its owned files. A crash may
        // strand our own directory but can never reopen missing user media.
        try fm.removeItem(at:path)
        current=nil
        try fm.removeItem(at:directory)
    }
}

#if DEBUG
extension FastCropStore {
    func debugReviewFixture()throws->FastCropBatch {
        guard customRoot != nil else { throw Issue.invalid }
        let batch=try create(count:3)
        for (index,id) in batch.items.prefix(2).map(\.id).enumerated() {
            let url=try root().appendingPathComponent(UUID().uuidString+".png")
            defer { try? fm.removeItem(at:url) }
            guard let context=CGContext(data:nil,width:320,height:180,bitsPerComponent:8,bytesPerRow:320*4,
              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Issue.invalid }
            context.setFillColor(red:index==0 ? 0.9 : 0.12,green:index==0 ? 0.18 : 0.8,blue:0.15,alpha:1)
            context.fill(CGRect(x:0,y:0,width:320,height:180))
            if index==0 { context.setFillColor(red:0,green:0,blue:0,alpha:1);context.fill(CGRect(x:0,y:0,width:320,height:13)) }
            guard let image=context.makeImage(),let writer=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil) else { throw Issue.invalid }
            CGImageDestinationAddImage(writer,image,nil)
            guard CGImageDestinationFinalize(writer) else { throw Issue.invalid }
            _=try stage(id,source:url)
            _=try process(id)
        }
        let done=try fail(batch.items[2].id)
        guard done.items[0].crop==PixelRect(x:0,y:0,width:320,height:167),done.items[1].phase == .noBorder,
              done.reviewableIDs==Array(batch.items.prefix(2).map(\.id)) else { throw Issue.invalid }
        return done
    }

    /// Actual native PNG decode, single-bottom-edge crop, no-border refusal,
    /// journal reopening and an uncertain Photos-write simulation. No Photos
    /// permission or actual library mutation is needed for this fixture.
    static func qualify(in root:URL) async throws -> String {
        let local=root.appendingPathComponent("fast-crop-queue",isDirectory:true)
        func fixture(_ name:String,_ border:Int,dark:Bool=false,ambiguous:Bool=false)throws->URL {
            let path=root.appendingPathComponent(name+".png")
            guard let c=CGContext(data:nil,width:320,height:180,bitsPerComponent:8,bytesPerRow:320*4,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw Issue.invalid }
            c.setFillColor(red:dark ? 0.075 : 0.9,green:dark ? 0.09 : 0.18,blue:dark ? 0.11 : 0.15,alpha:1)
            c.fill(CGRect(x:0,y:0,width:320,height:180))
            if dark {
                c.setFillColor(red:0.12,green:0.14,blue:0.17,alpha:1)
                c.fill(CGRect(x:105,y:25,width:120,height:130))
            }
            if border>0 {
                c.setFillColor(red:0,green:0,blue:0,alpha:1)
                c.fill(CGRect(x:0,y:0,width:320,height:border))
            }
            if ambiguous {
                // A mark touches the bottom edge: cannot distinguish UI
                // indicator from real content. Refuse rather than discard it.
                c.setFillColor(red:1,green:1,blue:1,alpha:1)
                c.fill(CGRect(x:140,y:0,width:40,height:3))
            }
            guard let image=c.makeImage(),let writer=CGImageDestinationCreateWithURL(path as CFURL,UTType.png.identifier as CFString,1,nil)
            else { throw Issue.invalid }
            CGImageDestinationAddImage(writer,image,nil)
            guard CGImageDestinationFinalize(writer) else { throw Issue.invalid }
            return path
        }
        let bottom=try fixture("bottom-edge",13), plain=try fixture("no-edge",0)
        let dark=try fixture("dark-full-bleed",0,dark:true)
        let ambiguous=try fixture("ambiguous-edge",13,ambiguous:true)
        let bottomBytes=try Data(contentsOf:bottom), plainBytes=try Data(contentsOf:plain)
        let darkBytes=try Data(contentsOf:dark), ambiguousBytes=try Data(contentsOf:ambiguous)
        let store=FastCropStore(root:local)
        let created=try await store.create(count:5)
        let a=created.items[0].id,b=created.items[1].id
        let c=created.items[2].id,d=created.items[3].id
        _=try await store.stage(a,source:bottom)
        _=try await store.stage(b,source:plain)
        _=try await store.stage(c,source:dark)
        _=try await store.stage(d,source:ambiguous)
        let resumed=FastCropStore(root:local)
        guard let recovered=try await resumed.restore(),recovered.stagedIDs==[a,b,c,d],
              recovered.items[4].phase == .failed else { throw Issue.invalid }
        let cropped=try await resumed.process(a)
        guard cropped.items[0].crop==PixelRect(x:0,y:0,width:320,height:167) else { throw Issue.invalid }
        _=try await resumed.process(b)
        _=try await resumed.process(c)
        let finished=try await resumed.process(d)
        let files=try await resumed.publicFiles()
        guard finished.items[1].phase == .noBorder,finished.items[2].phase == .noBorder,
              finished.items[3].phase == .noBorder,files.count==1,let file=files[a],
              let imageSource=CGImageSourceCreateWithURL(file as CFURL,nil),
              let image=CGImageSourceCreateImageAtIndex(imageSource,0,nil),image.width==320,image.height==167,
              let pixel=image.cropping(to:CGRect(x:160,y:166,width:1,height:1)),
              let ctx=CGContext(data:nil,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Issue.invalid }
        ctx.draw(pixel,in:CGRect(x:0,y:0,width:1,height:1))
        guard let rgb=ctx.data?.assumingMemoryBound(to:UInt8.self),rgb[0]>180,rgb[1]<100,rgb[2]<100,
              try Data(contentsOf:bottom)==bottomBytes,try Data(contentsOf:plain)==plainBytes,
              try Data(contentsOf:dark)==darkBytes,try Data(contentsOf:ambiguous)==ambiguousBytes else { throw Issue.invalid }
        let cropReview=try await resumed.review(a,expected:finished)
        let plainReview=try await resumed.review(b,expected:finished)
        guard cropReview.id==a,cropReview.original.width==320,cropReview.original.height==180,
              let croppedPreview=cropReview.cropped,croppedPreview.width==320,croppedPreview.height==167,
              plainReview.id==b,plainReview.original.width==320,plainReview.cropped==nil,
              finished.reviewNeighbor(of:a,direction:1)==b,finished.reviewNeighbor(of:d,direction:1)==nil,
              try Data(contentsOf:bottom)==bottomBytes,try Data(contentsOf:plain)==plainBytes else { throw Issue.invalid }
        let borderPixel=RetouchQualification.pixel(cropReview.original,160,179)
        let retainedPixel=RetouchQualification.pixel(croppedPreview,160,166)
        guard borderPixel.prefix(3).allSatisfy({$0<5}),retainedPixel[0]>180,retainedPixel[1]<100,
              retainedPixel[2]<100 else { throw Issue.invalid }
        // Simulate process loss immediately before/after Photos change completion.
        guard let singleApproval=FastCropCopyAdmission(expected:finished,ids:finished.readyIDs) else { throw Issue.invalid }
        _=try await resumed.prepareSave(singleApproval)
        do {
            _=try await resumed.review(a,expected:finished)
            throw Issue.missing
        } catch Issue.invalid {}
        let afterCrash=FastCropStore(root:local)
        guard let journal=try await afterCrash.restore(),journal.items[0].phase == .saveUnknown,
              journal.readyIDs.isEmpty else { throw Issue.invalid }
        try await afterCrash.clear()
        guard try Data(contentsOf:bottom)==bottomBytes,try Data(contentsOf:plain)==plainBytes,
              try Data(contentsOf:dark)==darkBytes,try Data(contentsOf:ambiguous)==ambiguousBytes else { throw Issue.invalid }
        // A 50-photo interrupted batch: seven owned inputs survive, 43
        // provider handles do not. Retain the checked outputs across explicit
        // reselection, including an independently verified uncertain save.
        let large=try await afterCrash.create(count:50)
        let firstSeven=Array(large.items.prefix(7).map(\.id))
        for (index,id) in firstSeven.enumerated() {
            _=try await afterCrash.stage(id,source:index<2 ? bottom : plain)
        }
        let restart=FastCropStore(root:local)
        guard let recoveredLarge=try await restart.restore(),recoveredLarge.reselectableIDs.count==43,
              recoveredLarge.stagedIDs==firstSeven,recoveredLarge.scannedCount==0 else { throw Issue.invalid }
        let firstResult=try await restart.process(firstSeven[0])
        guard let firstApproval=FastCropCopyAdmission(expected:firstResult,ids:firstResult.readyIDs) else { throw Issue.invalid }
        _=try await restart.prepareSave(firstApproval)
        let resumeLarge=FastCropStore(root:local)
        guard let interrupted=try await resumeLarge.restore(),interrupted.items[0].phase == .saveUnknown
        else { throw Issue.invalid }
        var result=interrupted
        for id in firstSeven.dropFirst() { result=try await resumeLarge.process(id) }
        guard result.scannedCount==7,result.resolvedCount==50,result.failedCount==43,
              result.readyIDs==[firstSeven[1]],result.reselectableIDs.count==43,
              let previous=try await resumeLarge.publicFiles()[firstSeven[1]] else { throw Issue.invalid }
        let previousBytes=try Data(contentsOf:previous)
        let (replacement,ids)=try await resumeLarge.replaceMissing(count:2,expected:result)
        guard ids.count==2,Set(ids).isDisjoint(with:Set(large.items.map(\.id))),
              replacement.items.prefix(7).elementsEqual(result.items.prefix(7)),
              replacement.reselectableIDs.count==41,replacement.scannedCount==7,
              replacement.awaitingIDs==ids else { throw Issue.invalid }
        do {
            _=try await resumeLarge.replaceMissing(count:1,expected:result)
            throw Issue.missing
        } catch Issue.invalid {}
        _=try await resumeLarge.stage(ids[0],source:bottom)
        _=try await resumeLarge.fail(ids[1])
        let updated=try await resumeLarge.process(ids[0])
        guard updated.scannedCount==8,updated.failedCount==42,updated.resolvedCount==50,
              updated.items[0].phase == .saveUnknown,updated.readyIDs==[firstSeven[1],ids[0]],
              try Data(contentsOf:previous)==previousBytes,
              try Data(contentsOf:bottom)==bottomBytes,try Data(contentsOf:plain)==plainBytes else { throw Issue.invalid }
        try await resumeLarge.clear()
        // Replay the precise process-loss window after a complete private
        // rename but before the journal transaction. The second input is
        // only a scratch, not a finished copy; never count or decode it.
        let moved=try await resumeLarge.create(count:3)
        let movedIDs=moved.items.map(\.id)
        let directory=local.appendingPathComponent(moved.id.uuidString,isDirectory:true)
        let owned=directory.appendingPathComponent(movedIDs[0].uuidString+".source")
        let partial=directory.appendingPathComponent(movedIDs[1].uuidString+".source.pending")
        try FileManager.default.copyItem(at:bottom,to:owned)
        try FileManager.default.copyItem(at:plain,to:partial)
        let crashWindow=FastCropStore(root:local)
        guard let recoveredMoved=try await crashWindow.restore(),recoveredMoved.stagedIDs==[movedIDs[0]],
              recoveredMoved.reselectableIDs==Array(movedIDs.dropFirst()),recoveredMoved.scannedCount==0,
              try Data(contentsOf:owned)==bottomBytes else { throw Issue.invalid }
        let recoveredCrop=try await crashWindow.process(movedIDs[0])
        guard recoveredCrop.items[0].crop==PixelRect(x:0,y:0,width:320,height:167),
              recoveredCrop.scannedCount==1,recoveredCrop.failedCount==2,
              try Data(contentsOf:bottom)==bottomBytes,try Data(contentsOf:plain)==plainBytes else { throw Issue.invalid }
        try await crashWindow.clear()
        let choice=try await crashWindow.create(count:3)
        var ready=choice
        for id in choice.items.map(\.id) {
            _=try await crashWindow.stage(id,source:bottom)
            ready=try await crashWindow.process(id)
        }
        let selected=[choice.items[0].id,choice.items[2].id],excluded=choice.items[1].id
        guard let approval=FastCropCopyAdmission(expected:ready,ids:selected),
              let excludedFile=try await crashWindow.publicFiles()[excluded] else { throw Issue.invalid }
        let excludedBytes=try Data(contentsOf:excludedFile)
        let (writing,admittedIDs,outputs)=try await crashWindow.prepareSave(approval)
        guard admittedIDs==selected,outputs.count==2,writing.readyIDs==[excluded],
              outputs.allSatisfy({$0 != excludedFile}) else { throw Issue.invalid }
        let recoveredChoice=FastCropStore(root:local)
        guard let quarantined=try await recoveredChoice.restore(),quarantined.readyIDs==[excluded],
              quarantined.items[0].phase == .saveUnknown,quarantined.items[2].phase == .saveUnknown,
              try Data(contentsOf:excludedFile)==excludedBytes else { throw Issue.invalid }
        do { _=try await recoveredChoice.prepareSave(approval);throw Issue.missing } catch Issue.invalid {}
        guard let later=FastCropCopyAdmission(expected:quarantined,ids:[excluded]) else { throw Issue.invalid }
        let (_,remaining,remainingFiles)=try await recoveredChoice.prepareSave(later)
        guard remaining==[excluded],remainingFiles==[excludedFile] else { throw Issue.invalid }
        _=try await recoveredChoice.finishSave(remaining,success:true)
        try await recoveredChoice.clear()
        return "FAST_CROP_BATCH_V1: actual 320×180 bottom-only 13px black border → 320×167 PNG, final retained red row, no-border/dark full-bleed/ambiguous edge unchanged with no extra output, durable staged input resume, interrupted save never repeated, source bytes unchanged. | FAST_CROP_RESELECT_V1: 50 selected, seven actual local PNG checks and 43 missing after relaunch; reselected two fresh slots, one recovered crop and one failed input, prior ready PNG unchanged, uncertain save never retried, original bytes unchanged. | FAST_CROP_MOVED_SOURCE_V1: actual completed private PNG move recovered after simulated journal interruption; incomplete scratch refused; verified 320×167 crop, source bytes unchanged. | FAST_CROP_REVIEW_V1: actual original 320×180 and cropped 320×167 thumbnails, removed black border and retained red pixel, no-border original-only, ordered next/previous, stale saving journal refused, original bytes unchanged. | FAST_CROP_COPY_SUBSET_V1: actual three cropped PNGs, two exact selected save paths, restart quarantines only admitted two, excluded PNG bytes intact and later separate save admission, stale approval refused; no Photos writes."
    }
}
#endif
