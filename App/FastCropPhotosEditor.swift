import Foundation
@preconcurrency import Photos
@preconcurrency import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Optional, explicitly confirmed, reversible PhotoKit edits. This adapter
/// never issues a delete request. Only current-session screenshot identities
/// with matching content bytes and crop geometry are admitted.
struct FastCropOriginalFile:Sendable {
    let queueID:UUID
    let assetID:String
    let sourceURL:URL
    let croppedURL:URL
    let width:Int
    let height:Int
    let crop:PixelRect
}

@MainActor
enum FastCropPhotosEditor {
    enum Issue:LocalizedError {
        case permission, changed, unsupported, output
        var errorDescription:String? {
            switch self {
            case .permission:"Editing the original requires explicit Photos access."
            case .changed:"A screenshot changed or its exact current source differs. No originals were edited; save a copy instead."
            case .unsupported:"This reversible mode supports up to six eligible screenshots with their original content available locally."
            case .output:"The reversible Photos JPEG could not be verified. No originals were edited."
            }
        }
    }

    struct Prepared {
        let asset:PHAsset
        let date:Date
        let output:PHContentEditingOutput
    }

    private struct Adjustment:Codable {
        let width:Int
        let height:Int
        let crop:PixelRect
    }

    static func prepare(_ files:[FastCropOriginalFile]) async throws -> [Prepared] {
        guard FastCropOriginalGuard.validBatch(files.map(\.assetID)) else { throw Issue.unsupported }
        var status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        if status == .notDetermined { status=await PHPhotoLibrary.requestAuthorization(for:.readWrite) }
        try Task.checkCancellation()
        guard status == .authorized || status == .limited else { throw Issue.permission }
        var prepared:[Prepared]=[]
        for file in files {
            try Task.checkCancellation()
            let asset=try asset(file.assetID)
            guard let date=asset.modificationDate else { throw Issue.changed }
            let input=try await contentInput(asset)
            try Task.checkCancellation()
            guard let original=input.fullSizeImageURL else { throw Issue.unsupported }
            let output=PHContentEditingOutput(contentEditingInput:input)
            let destination=output.renderedContentURL
            guard let orientation=Int32(exactly:input.fullSizeImageOrientation) else { throw Issue.changed }
            let task=Task.detached(priority:.utility) {
                try renderVerified(file,source:original,orientation:orientation,to:destination)
            }
            try await withTaskCancellationHandler(operation:{ try await task.value },onCancel:{ task.cancel() })
            let data=try JSONEncoder().encode(Adjustment(width:file.width,height:file.height,crop:file.crop))
            output.adjustmentData=PHAdjustmentData(formatIdentifier:"io.github.triple6xseven.zxctouch.fastcrop",
                                                  formatVersion:"1",data:data)
            prepared.append(.init(asset:asset,date:date,output:output))
        }
        try Task.checkCancellation()
        return prepared
    }

    /// Re-read all identities immediately before commit. No partial transaction
    /// if even one item changed after preparation.
    static func validateCurrent(_ prepared:[Prepared]) throws {
        for entry in prepared {
            let current=try asset(entry.asset.localIdentifier)
            guard current.modificationDate==entry.date else { throw Issue.changed }
        }
    }

    static func commit(_ prepared:[Prepared]) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            for entry in prepared {
                PHAssetChangeRequest(for:entry.asset).contentEditingOutput=entry.output
            }
        }
    }

    private static func asset(_ id:String)throws->PHAsset {
        let status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard status == .authorized || status == .limited else { throw Issue.permission }
        let options=PHFetchOptions();options.includeHiddenAssets=false
        let values=PHAsset.fetchAssets(withLocalIdentifiers:[id],options:options)
        guard values.count==1,let asset=values.firstObject,!asset.isHidden,
              asset.mediaType == .image,asset.mediaSubtypes.contains(.photoScreenshot),
              asset.canPerform(.content) else { throw Issue.unsupported }
        return asset
    }

    private static func contentInput(_ asset:PHAsset) async throws -> PHContentEditingInput {
        let options=PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed=false
        // Request the current rendered representation. Never discard an
        // existing adjustment by claiming we understand another editor.
        options.canHandleAdjustmentData={ _ in false }
        return try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<PHContentEditingInput,Error>) in
            asset.requestContentEditingInput(with:options) { input,_ in
                if let input { continuation.resume(returning:input) }
                else { continuation.resume(throwing:Issue.unsupported) }
            }
        }
    }

    private nonisolated static func digest(_ url:URL)throws->Data {
        let resource=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard resource.isRegularFile==true,resource.isSymbolicLink==false,
              let bytes=resource.fileSize,bytes>0,Int64(bytes)<=FastCropBatch.maximumItemBytes
        else { throw Issue.unsupported }
        let handle=try FileHandle(forReadingFrom:url)
        defer { try? handle.close() }
        var hash=SHA256(),count=0
        while let chunk=try handle.read(upToCount:1024*1024),!chunk.isEmpty {
            try Task.checkCancellation()
            count+=chunk.count;guard count<=bytes else { throw Issue.changed }
            hash.update(data:chunk)
        }
        guard count==bytes else { throw Issue.changed }
        return Data(hash.finalize())
    }

    private nonisolated static func opaque(_ image:CGImage)throws->Bool {
        switch image.alphaInfo {
        case .none,.noneSkipFirst,.noneSkipLast:return true
        default:break
        }
        let w=image.width,h=image.height
        guard w>0,h>0,w<=4096,h<=4096 else { return false }
        // CGContext requires a real color space in Swift. Decode RGBA in
        // bounded strips instead of a full 64 MiB image or unsupported
        // alpha-only context. Every alpha byte must be fully opaque.
        let rows=min(64,h), stride=w*4
        let colorSpace=CGColorSpaceCreateDeviceRGB()
        let bitmap=CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var pixels=[UInt8](repeating:0,count:stride*rows)
        for y in Swift.stride(from:0,to:h,by:rows) {
            try Task.checkCancellation()
            let count=min(rows,h-y)
            guard let strip=image.cropping(to:CGRect(x:0,y:y,width:w,height:count)) else { throw Issue.output }
            let clear=try pixels.withUnsafeMutableBytes { base -> Bool in
                guard let ptr=base.baseAddress,
                      let ctx=CGContext(data:ptr,width:w,height:count,bitsPerComponent:8,bytesPerRow:stride,
                                        space:colorSpace,bitmapInfo:bitmap) else { throw Issue.output }
                ctx.setBlendMode(.copy)
                ctx.draw(strip,in:CGRect(x:0,y:0,width:w,height:count))
                let bytes=base.bindMemory(to:UInt8.self)
                return Swift.stride(from:3,to:stride*count,by:4).allSatisfy{ bytes[$0]==255 }
            }
            if !clear { return false }
        }
        return true
    }

    private nonisolated static func renderVerified(_ file:FastCropOriginalFile,source:URL,
                                                    orientation:Int32,to output:URL)throws {
        try autoreleasepool {
            guard let provider=CGImageSourceCreateWithURL(source as CFURL,nil),
                  let props=CGImageSourceCopyPropertiesAtIndex(provider,0,nil) as? [CFString:Any],
                  ((props[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1)==orientation else {
                throw Issue.changed
            }
            let stagedDigest=try digest(file.sourceURL), currentDigest=try digest(source)
            let expected=FastCropOriginalGuard.Snapshot(assetID:file.assetID,sha256:stagedDigest,width:file.width,height:file.height,crop:file.crop)
            let (image,detected)=try MediaAnalysis.exactStillBorderCrop(source)
            guard detected.didCrop,let crop=detected.rect else { throw Issue.changed }
            let current=FastCropOriginalGuard.Snapshot(assetID:file.assetID,sha256:currentDigest,width:image.width,height:image.height,crop:crop)
            guard FastCropOriginalGuard.admits(staged:expected,current:current),
                  let cropped=image.cropping(to:CGRect(x:crop.x,y:crop.y,width:crop.width,height:crop.height)),
                  try opaque(cropped) else { throw Issue.changed }
            try Task.checkCancellation()
            // PhotoKit's rendered still edit is JPEG. The original is retained
            // by Photos for Revert; this is intentionally not lossless PNG.
            guard let writer=CGImageDestinationCreateWithURL(output as CFURL,UTType.jpeg.identifier as CFString,1,nil)
            else { throw Issue.output }
            CGImageDestinationAddImage(writer,cropped,[kCGImageDestinationLossyCompressionQuality:1.0,
                                                          kCGImagePropertyOrientation:1] as CFDictionary)
            guard CGImageDestinationFinalize(writer),
                  let check=CGImageSourceCreateWithURL(output as CFURL,nil),
                  let properties=CGImageSourceCopyPropertiesAtIndex(check,0,nil) as? [CFString:Any],
                  (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue==crop.width,
                  (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue==crop.height else { throw Issue.output }
            try Task.checkCancellation()
        }
    }
}

#if DEBUG
extension FastCropPhotosEditor {
    /// Actual JPEG render/identity refusal with synthetic local inputs. This
    /// does not grant Photos access or claim a real library edit was tested.
    static func qualify(source:URL,in root:URL) async throws -> String {
        let task=Task.detached(priority:.utility) {
            // Exercise the real alpha conversion at a strip boundary and
            // in the last partial strip. JPEG must never flatten transparent
            // source content in this reversible original-edit mode.
            let bitmap=CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let ctx=CGContext(data:nil,width:16,height:129,bitsPerComponent:8,bytesPerRow:64,
                                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:bitmap) else { throw Issue.output }
            ctx.setFillColor(red:1,green:0.5,blue:0.2,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:16,height:129))
            guard let solid=ctx.makeImage(),try opaque(solid) else { throw Issue.output }
            ctx.clear(CGRect(x:7,y:0,width:1,height:1))
            guard let transparent=ctx.makeImage(),try !opaque(transparent) else { throw Issue.output }
            ctx.setFillColor(red:1,green:0.5,blue:0.2,alpha:1)
            ctx.fill(CGRect(x:7,y:0,width:1,height:1))
            ctx.clear(CGRect(x:7,y:64,width:1,height:1))
            guard let boundary=ctx.makeImage(),try !opaque(boundary) else { throw Issue.output }
            let before=try Data(contentsOf:source)
            let (image,detected)=try MediaAnalysis.exactStillBorderCrop(source)
            guard detected.didCrop,let rect=detected.rect else { throw Issue.output }
            let file=FastCropOriginalFile(queueID:UUID(),assetID:"synthetic-screenshot",sourceURL:source,
                                          croppedURL:source,width:image.width,height:image.height,crop:rect)
            let rendered=root.appendingPathComponent("fastcrop-reversible.jpg")
            try renderVerified(file,source:source,orientation:1,to:rendered)
            guard let reopened=CGImageSourceCreateWithURL(rendered as CFURL,nil),
                  let decoded=CGImageSourceCreateImageAtIndex(reopened,0,nil),
                  decoded.width==rect.width,decoded.height==rect.height,
                  CGImageSourceGetType(reopened).map({ $0 as String }) == UTType.jpeg.identifier,
                  try Data(contentsOf:source)==before else { throw Issue.output }
            let wrong=FastCropOriginalFile(queueID:UUID(),assetID:"synthetic-screenshot",sourceURL:source,
                                           croppedURL:source,width:image.width,height:image.height,
                                           crop:PixelRect(x:rect.x,y:rect.y,width:rect.width-1,height:rect.height))
            let rejected=root.appendingPathComponent("fastcrop-refused.jpg")
            do { try renderVerified(wrong,source:source,orientation:1,to:rejected);throw Issue.output }
            catch Issue.changed {}
            guard !FileManager.default.fileExists(atPath:rejected.path),try Data(contentsOf:source)==before else { throw Issue.output }
            return "FAST_CROP_REVERSIBLE_RENDER_V1: actual verified JPEG \(decoded.width)×\(decoded.height), stale crop refusal before file write, transparent strip edges rejected, source bytes unchanged; Photos commit/revert requires physical device test."
        }
        return try await task.value
    }
}
#endif
