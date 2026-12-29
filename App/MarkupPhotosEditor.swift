// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import Photos
@preconcurrency import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import EditingCore

struct MarkupOriginalJob: Sendable {
    let index: Int
    let assetID: String
    let file: PickerOwnedFile
    let document: MarkupDocument
}

/// The same Photos asset is updated reversibly with an explicitly supported
/// PNG rendered representation. No deletion, recreation, silent JPEG conversion
/// or fallback to another output mode is performed.
@MainActor
enum MarkupPhotosEditor {
    enum Issue: LocalizedError {
        case permission, changed, unsupported, output, metadata
        var errorDescription: String? {
            switch self {
            case .permission: return String(localized:"Editing in Photos requires explicit library access.")
            case .changed: return String(localized:"The selected photo changed. No originals were edited; select it again.")
            case .unsupported: return String(localized:"This photo or Photos configuration does not support a verified lossless PNG edit. Save a separate copy explicitly if needed.")
            case .output: return String(localized:"Could not verify the full-resolution edited PNG. No originals were edited.")
            case .metadata: return String(localized:"Compatible capture metadata could not be preserved. No originals were edited.")
            }
        }
    }
    private struct Prepared {
        let asset: PHAsset
        let date: Date
        let output: PHContentEditingOutput
    }
    private struct Adjustment: Codable { let version: Int; let crop: PixelRect; let quarterTurns: Int; let markCount: Int }

    static func edit(_ jobs:[MarkupOriginalJob]) async throws {
        guard (1...6).contains(jobs.count), jobs.allSatisfy({ !$0.assetID.isEmpty && $0.document.hasEdits }),
              Set(jobs.map(\.assetID)).count==jobs.count else { throw Issue.unsupported }
        var status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        if status == .notDetermined { status=await PHPhotoLibrary.requestAuthorization(for:.readWrite) }
        try Task.checkCancellation()
        guard status == .authorized || status == .limited else { throw Issue.permission }
        var prepared:[Prepared]=[]
        for job in jobs {
            try Task.checkCancellation()
            let asset=try current(job.assetID)
            guard let date=asset.modificationDate else {throw Issue.changed}
            let input=try await contentInput(asset)
            try Task.checkCancellation()
            guard let url=input.fullSizeImageURL,let orientation=Int32(exactly:input.fullSizeImageOrientation) else {throw Issue.unsupported}
            let output=PHContentEditingOutput(contentEditingInput:input)
            guard output.supportedRenderedContentTypes.contains(.png) else {throw Issue.unsupported}
            let destination=try output.renderedContentURL(for:.png)
            let task=Task.detached(priority:.utility) {
                try renderVerified(job,source:url,orientation:orientation,to:destination)
            }
            let crop=try await withTaskCancellationHandler(operation:{try await task.value},onCancel:{task.cancel()})
            let encoded=try JSONEncoder().encode(Adjustment(version:1,crop:crop,quarterTurns:job.document.quarterTurns,markCount:job.document.strokes.count))
            output.adjustmentData=PHAdjustmentData(formatIdentifier:"io.github.triple6xseven.zxctouch.markup",formatVersion:"1",data:encoded)
            prepared.append(.init(asset:asset,date:date,output:output))
        }
        try Task.checkCancellation()
        // Defensive re-read immediately before the single atomic Photos change
        // request. PhotoKit does not expose a modification-date compare-and-swap.
        for item in prepared {
            let fresh=try current(item.asset.localIdentifier)
            guard fresh.modificationDate==item.date else {throw Issue.changed}
        }
        try await PHPhotoLibrary.shared().performChanges {
            for item in prepared { PHAssetChangeRequest(for:item.asset).contentEditingOutput=item.output }
        }
        // Do not check cancellation after a successful change receipt: the
        // caller must record the committed revision exactly once.
    }

    private static func current(_ id:String)throws->PHAsset {
        let status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard status == .authorized || status == .limited else {throw Issue.permission}
        let options=PHFetchOptions();options.includeHiddenAssets=false
        let found=PHAsset.fetchAssets(withLocalIdentifiers:[id],options:options)
        guard found.count==1,let asset=found.firstObject,asset.localIdentifier==id,!asset.isHidden,
              asset.mediaType == .image, !asset.mediaSubtypes.contains(.photoLive), !asset.mediaSubtypes.contains(.photoHDR),
              !asset.mediaSubtypes.contains(.photoDepthEffect),asset.canPerform(.content) else {throw Issue.unsupported}
        return asset
    }
    private static func contentInput(_ asset:PHAsset) async throws -> PHContentEditingInput {
        let options=PHContentEditingInputRequestOptions();options.isNetworkAccessAllowed=false
        options.canHandleAdjustmentData={_ in false}
        return try await withCheckedThrowingContinuation { (continuation:CheckedContinuation<PHContentEditingInput,Error>) in
            asset.requestContentEditingInput(with:options) { input,_ in
                if let input {continuation.resume(returning:input)} else {continuation.resume(throwing:Issue.unsupported)}
            }
        }
    }
    private nonisolated static func digest(_ url:URL)throws->Data {
        let info=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true,info.isSymbolicLink==false,let count=info.fileSize,count>0,
              Int64(count)<=FastCropBatch.maximumItemBytes else {throw Issue.unsupported}
        let file=try FileHandle(forReadingFrom:url);defer {try? file.close()}
        var hash=SHA256(),read=0
        while let chunk=try file.read(upToCount:1024*1024),!chunk.isEmpty {
            try Task.checkCancellation(); read+=chunk.count;guard read<=count else {throw Issue.changed};hash.update(data:chunk)
        }
        guard read==count else {throw Issue.changed};return Data(hash.finalize())
    }
    /// A lossless encoder witness uses only bounded RGBA strips and the actual
    /// retained color space. Comparing rendered PNG against the rendered image
    /// prevents a higher-quality setting from masquerading as bit-exact output.
    private nonisolated static func pixels(_ image:CGImage,space:CGColorSpace)throws->Data {
        var hash=SHA256();let w=image.width
        guard w>0,image.height>0,max(w,image.height)<=4096 else {throw Issue.output}
        for y in stride(from:0,to:image.height,by:64) {
            try Task.checkCancellation();let h=min(64,image.height-y)
            guard let strip=image.cropping(to:CGRect(x:0,y:y,width:w,height:h)),
                  let ctx=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:space,
                 bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data=ctx.data else {throw Issue.output}
            ctx.interpolationQuality = .none;ctx.setBlendMode(.copy)
            ctx.draw(strip,in:CGRect(x:0,y:0,width:w,height:h))
            hash.update(data:Data(bytesNoCopy:data,count:w*h*4,deallocator:.none))
        }
        return Data(hash.finalize())
    }
    /// Preserve compatible capture metadata explicitly. Do not copy stale
    /// thumbnail, orientation or dimension fields over newly rendered pixels.
    private nonisolated static func captureMetadata(_ props:[CFString:Any])->[CFString:Any] {
        var output:[CFString:Any]=[:]
        let groups:[(CFString,[CFString])]=[
            (kCGImagePropertyTIFFDictionary,[kCGImagePropertyTIFFMake,kCGImagePropertyTIFFModel,kCGImagePropertyTIFFDateTime,kCGImagePropertyTIFFArtist,kCGImagePropertyTIFFCopyright]),
            (kCGImagePropertyExifDictionary,[kCGImagePropertyExifDateTimeOriginal,kCGImagePropertyExifDateTimeDigitized,kCGImagePropertyExifLensMake,kCGImagePropertyExifLensModel,kCGImagePropertyExifExposureTime,kCGImagePropertyExifFNumber,kCGImagePropertyExifISOSpeedRatings,kCGImagePropertyExifFocalLength])
        ]
        for (group,keys) in groups {
            guard let source=props[group] as? [CFString:Any] else {continue}
            var kept:[CFString:Any]=[:];for key in keys {if let value=source[key] {kept[key]=value}}
            if !kept.isEmpty {output[group]=kept}
        }
        for key in [kCGImagePropertyGPSDictionary,kCGImagePropertyIPTCDictionary] {if let value=props[key] {output[key]=value}}
        return output
    }
    private nonisolated static func renderVerified(_ job:MarkupOriginalJob,source:URL,orientation:Int32,to output:URL)throws->PixelRect {
        try autoreleasepool {
            guard try digest(job.file.url)==digest(source) else {throw Issue.changed}
            guard let provider=CGImageSourceCreateWithURL(source as CFURL,nil),CGImageSourceGetCount(provider)==1,
                  let type=CGImageSourceGetType(provider).map({$0 as String}),[UTType.png.identifier,UTType.jpeg.identifier].contains(type),
                  let props=CGImageSourceCopyPropertiesAtIndex(provider,0,nil) as? [CFString:Any],
                  ((props[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1)==orientation else {throw Issue.unsupported}
            let renderer=PhotoRenderer()
            guard let dimensions=renderer.uprightDimensions(source),max(dimensions.width,dimensions.height)<=4096 else {throw Issue.unsupported}
            let image=try renderer.load(source,maxPixelSize:4096)
            guard CGFloat(image.width)==dimensions.width,CGFloat(image.height)==dimensions.height,image.bitsPerComponent==8,
                  let space=image.colorSpace,space.model == .rgb,let name=space.name,
                  name==CGColorSpace.sRGB || name==CGColorSpace.displayP3,
                  let crop=job.document.cropRect(width:image.width,height:image.height) else {throw Issue.unsupported}
            // HDR and unsupported auxiliary representations were refused at
            // admission; assume neither arbitrary profile conversion nor JPEG.
            let edited=try MarkupPainter.render(image,document:job.document,preserveColorSpace:true)
            var metadata=captureMetadata(props);let expected=metadata
            metadata[kCGImagePropertyOrientation]=1
            metadata[kCGImagePropertyPixelWidth]=edited.width;metadata[kCGImagePropertyPixelHeight]=edited.height
            if var exif=metadata[kCGImagePropertyExifDictionary] as? [CFString:Any] {
                exif[kCGImagePropertyExifPixelXDimension]=edited.width;exif[kCGImagePropertyExifPixelYDimension]=edited.height
                metadata[kCGImagePropertyExifDictionary]=exif
            }
            guard let writer=CGImageDestinationCreateWithURL(output as CFURL,UTType.png.identifier as CFString,1,nil) else {throw Issue.output}
            CGImageDestinationAddImage(writer,edited,metadata as CFDictionary)
            guard CGImageDestinationFinalize(writer),let check=CGImageSourceCreateWithURL(output as CFURL,nil),
                  CGImageSourceGetType(check).map({$0 as String})==UTType.png.identifier,
                  let decoded=CGImageSourceCreateImageAtIndex(check,0,nil),decoded.width==edited.width,decoded.height==edited.height,
                  decoded.colorSpace?.name==name,
                  let written=CGImageSourceCopyPropertiesAtIndex(check,0,nil) as? [CFString:Any],
                  ((written[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)==1,
                  try pixels(decoded,space:space)==pixels(edited,space:space) else {throw Issue.output}
            guard NSDictionary(dictionary:expected).isEqual(NSDictionary(dictionary:captureMetadata(written))) else {throw Issue.metadata}
            try Task.checkCancellation();return crop
        }
    }
}
