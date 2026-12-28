import Foundation
@preconcurrency import Photos
@preconcurrency import UIKit
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Ephemeral results only. The Home view never calls this reader and the batch
/// journal never persists local Photos identifiers, previews or metadata.
struct RecentScreenshotCandidate: Identifiable, Sendable {
    let id:String
    let preview:Data?
}

enum RecentScreenshotReader {
    private enum Issue:LocalizedError {
        case permission, unavailable, invalid
        var errorDescription:String? {
            switch self {
            case .permission: "Choose screenshots with the system picker, or allow selected Photos access for recent suggestions."
            case .unavailable: "A selected screenshot is not available locally."
            case .invalid: "The screenshot's original orientation or format could not be verified."
            }
        }
    }

    /// Only call from a deliberate button in the Fast Crop panel. Limited
    /// access is respected: 'recent' means the newest *visible to this app*.
    @MainActor static func requestCandidates() async throws -> [RecentScreenshotCandidate] {
        var permission=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        if permission == .notDetermined { permission=await PHPhotoLibrary.requestAuthorization(for:.readWrite) }
        try Task.checkCancellation()
        guard permission == .authorized || permission == .limited else { throw Issue.permission }
        let worker=Task.detached(priority:.utility) { try loadCandidates() }
        return try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel() })
    }

    private static func options() -> PHFetchOptions {
        let options=PHFetchOptions()
        options.includeHiddenAssets=false
        return options
    }

    private static func loadCandidates() throws -> [RecentScreenshotCandidate] {
        try Task.checkCancellation()
        let query=options()
        query.predicate=NSPredicate(format:"(mediaSubtypes & %d) != 0",Int(PHAssetMediaSubtype.photoScreenshot.rawValue))
        query.sortDescriptors=[NSSortDescriptor(key:"creationDate",ascending:false)]
        query.fetchLimit=RecentScreenshotSelection.capacity
        let result=PHAsset.fetchAssets(with:.image,options:query)
        let request=PHImageRequestOptions()
        request.isSynchronous=true
        request.isNetworkAccessAllowed=false
        request.resizeMode = .fast
        request.version = .current
        let manager=PHImageManager.default()
        var candidates:[RecentScreenshotCandidate]=[]
        for index in 0..<min(result.count,RecentScreenshotSelection.capacity) {
            try Task.checkCancellation()
            let asset=result.object(at:index)
            guard !asset.isHidden,asset.mediaType == .image,asset.mediaSubtypes.contains(.photoScreenshot) else { continue }
            let thumbnail:Data?=autoreleasepool {
                var bytes:Data?
                manager.requestImage(for:asset,targetSize:CGSize(width:136,height:136),contentMode:.aspectFill,options:request) { image,info in
                    guard (info?[PHImageCancelledKey] as? Bool) != true,
                          (info?[PHImageResultIsDegradedKey] as? Bool) != true,let image,
                          max(image.size.width,image.size.height)*image.scale<=512,
                          let jpeg=image.jpegData(compressionQuality:0.65),jpeg.count<=256*1024 else { return }
                    bytes=jpeg
                }
                return bytes
            }
            candidates.append(.init(id:asset.localIdentifier,preview:thumbnail))
        }
        try Task.checkCancellation()
        return candidates
    }

    /// Revalidate the selected ID after permission changes. A full-size local
    /// rendered version is staged in an owned temporary file, not a thumbnail.
    /// No iCloud download is initiated by this recent helper.
    static func localFile(_ selectedID:String) async throws -> PickerOwnedFile {
        let worker=Task.detached(priority:.utility) { try loadLocalFile(selectedID) }
        return try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel() })
    }

    private static func loadLocalFile(_ selectedID:String) throws -> PickerOwnedFile {
        try Task.checkCancellation()
        let status=PHPhotoLibrary.authorizationStatus(for:.readWrite)
        guard status == .authorized || status == .limited else { throw Issue.permission }
        let result=PHAsset.fetchAssets(withLocalIdentifiers:[selectedID],options:options())
        guard result.count==1,let asset=result.firstObject,!asset.isHidden,
              asset.mediaType == .image,asset.mediaSubtypes.contains(.photoScreenshot),
              asset.pixelWidth>0,asset.pixelHeight>0,
              max(asset.pixelWidth,asset.pixelHeight)<=4096 else { throw Issue.unavailable }
        let options=PHImageRequestOptions()
        options.isSynchronous=true;options.isNetworkAccessAllowed=false;options.version = .current
        var delivered:(Data,CGImagePropertyOrientation)?
        PHImageManager.default().requestImageDataAndOrientation(for:asset,options:options) { data,_,orientation,info in
            guard (info?[PHImageCancelledKey] as? Bool) != true,
                  (info?[PHImageResultIsDegradedKey] as? Bool) != true,
                  let data,!data.isEmpty,Int64(data.count)<=FastCropBatch.maximumItemBytes else { return }
            delivered=(data,orientation)
        }
        try Task.checkCancellation()
        guard let (data,orientation)=delivered,
              let source=CGImageSourceCreateWithData(data as CFData,nil),
              CGImageSourceGetCount(source)==1,
              let type=CGImageSourceGetType(source),
              let ut=UTType(type as String),ut.conforms(to:.image),
              let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w=(props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let h=(props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              w>0,h>0,max(w,h)<=4096,
              // The shared full-resolution decoder relies on embedded
              // orientation; reject a separate conflicting hint rather than
              // silently crop the wrong side of a rotated screenshot.
              ((props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1)==orientation.rawValue
        else { throw Issue.invalid }
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent("angel-recent-input-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        let file=folder.appendingPathComponent("Screenshot."+(ut.preferredFilenameExtension ?? "image"))
        do {
            try data.write(to:file,options:[.atomic,.completeFileProtection])
            try Task.checkCancellation()
            return PickerOwnedFile(url:file,directory:folder)
        } catch { try? fm.removeItem(at:folder);throw error }
    }
}
