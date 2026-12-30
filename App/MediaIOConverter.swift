// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox
import EditingCore

struct MediaIOProbe: Sendable {
    enum Kind: Equatable, Sendable { case image, video }
    let kind: Kind
    let type: String
    let width: Int
    let height: Int
    let bytes: Int64
    let detail: String
}

/// One privately staged input. File provider URLs are borrowed, not moved.
struct MediaIOInput: Sendable {
    let stage: MediaIOOwnedStage
    let probe: MediaIOProbe
}
struct MediaIOReceipt: Sendable {
    let output: MediaIOOwnedOutput
    var url:URL {output.url}
    let bytes: Int64
    let detail: String
    let seconds: Double
    let pendingRetirement: MediaIOOwnedStage?
}

struct MediaIOStageRetirementFailure: LocalizedError, Sendable {
    let stage:MediaIOOwnedStage
    let message:String
    var errorDescription:String? {message}
}

private final class MediaIOCoordination: @unchecked Sendable {
    let coordinator = NSFileCoordinator(filePresenter:nil)
    func cancel() { coordinator.cancel() }
}

/// Local originals only, never the editor's composition or its rendered
/// preview. One caller-owned private directory; no partial public output.
@MainActor enum MediaIOConverter {
    nonisolated private static let maximumInputBytes: Int64 = 16 * 1024 * 1024 * 1024
    static func makeWorkspace() throws -> URL {
        let parent = try FileManager.default.url(for:.cachesDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        let root = parent.appendingPathComponent("Angel-MediaIO-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        return root
    }

    static func open(_ source: URL, in root: URL, writeLimit: Int64? = nil,
                     onVideoRefusal: (@MainActor (MediaIOEBMLProbe.StagedInspection)->Void)? = nil) async throws -> MediaIOInput {
        let stage = try MediaIOOwnedStage.create(in:root,filename:source.lastPathComponent)
        var refusalEvidence: MediaIOEBMLProbe.StagedInspection?
        do {
            let coordination=MediaIOCoordination()
            let worker=Task.detached(priority:.userInitiated) { try copyBorrowed(source,to:stage.file,coordination:coordination,writeLimit:writeLimit) }
            try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{ worker.cancel(); coordination.cancel() })
            try Task.checkCancellation()
            let count = try stage.verifiedBytes()
            let probe:MediaIOProbe
            if let photo = try await photoProbe(stage.file,bytes:count) { probe=photo }
            else {
                let video: VideoFacts
                do { video=try await videoFacts(stage.file,decodeProbe:true) }
                catch {
                    let original=error
                    // Optional evidence only on native video admission refusal.
                    // Read the existing private stage off-main, never the provider.
                    if onVideoRefusal != nil, !Task.isCancelled, !(original is CancellationError) {
                        let diagnostic=Task.detached(priority:.utility) { try MediaIOEBMLProbe.inspect(staged:stage) }
                        refusalEvidence=try? await withTaskCancellationHandler(operation:{try await diagnostic.value},onCancel:{diagnostic.cancel()})
                    }
                    throw original
                }
                probe = .init(kind:.video,type:"Video",width:video.width,height:video.height,bytes:count,
                              detail:"\(video.videoCodes.map(fourCC).joined(separator:", ")) · \(video.audioChannels) audio channel(s) · \(String(format:"%.2f",video.duration)) s · initial picture and any audio probed; hardware capability: \(video.videoCodes.allSatisfy{ VTIsHardwareDecodeSupported($0) } ? "yes" : "not reported")")
            }
            try Task.checkCancellation()
            return .init(stage:stage,probe:probe)
        } catch {
            let original=error
            do {try stage.discardChecked()}
            catch {throw MediaIOStageRetirementFailure(stage:stage,message:"Staging failed (\(original.localizedDescription)); temporary cleanup requires retry (\(error.localizedDescription)).")}
            // The caller can display metadata, but never changes the native
            // error identity or hides any checked retirement failure.
            if !Task.isCancelled, let refusalEvidence, refusalEvidence.evidence != nil {
                onVideoRefusal?(refusalEvidence)
            }
            throw original
        }
    }

    private nonisolated static func copyBorrowed(_ source:URL,to target:URL,coordination:MediaIOCoordination,writeLimit:Int64?) throws {
        guard source.isFileURL else { throw MediaIOIssue.badPath }
        let scope=source.startAccessingSecurityScopedResource(); defer { if scope { source.stopAccessingSecurityScopedResource() } }
        var error:NSError?, failure:Error?, didCopy=false
        coordination.coordinator.coordinate(readingItemAt:source,options:[],error:&error) { url in
            do {
                try Task.checkCancellation()
                let before=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.contentModificationDateKey])
                guard before.isRegularFile==true,before.isSymbolicLink != true,let size=before.fileSize,size>0 else { throw MediaIOIssue.badPath }
                guard Int64(size)<=maximumInputBytes else { throw MediaIOIssue.limit }
                guard FileManager.default.createFile(atPath:target.path,contents:nil) else { throw MediaIOIssue.badPath }
                let input=try FileHandle(forReadingFrom:url),output=try FileHandle(forWritingTo:target)
                defer { try? input.close(); try? output.close() }
                var total:Int64=0
                while true {
                    try Task.checkCancellation()
                    guard let chunk=try input.read(upToCount:1024*1024),!chunk.isEmpty else { break }
                    total += Int64(chunk.count)
                    guard total<=Int64(size) else { throw MediaIOIssue.failedVerification }
                    // Fixture can inject a short write budget without filling the disk.
                    if let writeLimit,total>writeLimit {throw MediaIOIssue.storageLimit}
                    try output.write(contentsOf:chunk)
                }
                try Task.checkCancellation()
                let after=try url.resourceValues(forKeys:[.fileSizeKey,.contentModificationDateKey])
                guard total==Int64(size),after.fileSize==size,after.contentModificationDate==before.contentModificationDate else { throw MediaIOIssue.failedVerification }
                didCopy=true
            } catch { failure=error }
        }
        if let failure { throw failure }; if let error { throw error }; if !didCopy { throw MediaIOIssue.failedVerification }
    }

    private static func photoProbe(_ url:URL,bytes:Int64) async throws -> MediaIOProbe? {
        let worker = Task.detached(priority:.userInitiated) { () throws -> MediaIOProbe? in
            try Task.checkCancellation()
            guard let source=CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),let type=CGImageSourceGetType(source) else { return nil }
            guard CGImageSourceGetCount(source)==1 else { throw MediaIOIssue.unsupported }
            let dims=try imageDimensions(source)
            return .init(kind:.image,type:type as String,width:dims.width,height:dims.height,bytes:bytes,detail:"Metadata read; conversion verifies full-size decoded pixels. One SDR still only.")
        }
        return try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
    }
    private nonisolated static func imageDimensions(_ source:CGImageSource) throws -> MediaIOPhotoDimensions {
        guard let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w=properties[kCGImagePropertyPixelWidth] as? Int,let h=properties[kCGImagePropertyPixelHeight] as? Int else { throw MediaIOIssue.failedVerification }
        return try .init(width:w,height:h,orientation:properties[kCGImagePropertyOrientation] as? Int ?? 1)
    }
    private nonisolated static func imageType(_ format:MediaIOImageFormat)->String {
        switch format { case .jpeg:return UTType.jpeg.identifier; case .png:return UTType.png.identifier; case .heic:return UTType.heic.identifier; case .tiff:return UTType.tiff.identifier }
    }
    static func imageFormats()->[MediaIOImageFormat] {
        let available=CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return MediaIOImageFormat.allCases.filter { available.contains(imageType($0)) }
    }
    /// Publication and removal have different terminal states. A verified
    /// output stays available, but a failed stage retirement is retained as a
    /// cleanup obligation to prevent silently accumulating staging links.
    private static func publish(_ stage:MediaIOOwnedStage,to destination:URL,detail:String,started:Double)throws->MediaIOReceipt {
        let ownership=try MediaIOOwnedOutput(staged:stage.file,destination:destination)
        let bytes=try stage.publish(to:destination)
        let pending:MediaIOOwnedStage?
        do {try stage.discardChecked();pending=nil} catch {pending=stage}
        return .init(output:ownership,bytes:bytes,detail:detail,seconds:ProcessInfo.processInfo.systemUptime-started,pendingRetirement:pending)
    }
    private static func retireFailed(_ stage:MediaIOOwnedStage,error original:Error)throws->Never {
        do {try stage.discardChecked()}
        catch {throw MediaIOStageRetirementFailure(stage:stage,message:"Conversion failed (\(original.localizedDescription)); temporary cleanup requires retry (\(error.localizedDescription)).")}
        throw original
    }

    static func convertPhoto(_ input:MediaIOInput,format:MediaIOImageFormat,alpha:MediaIOAlphaPolicy,in root:URL) async throws -> MediaIOReceipt {
        guard input.probe.kind == .image,imageFormats().contains(format) else { throw MediaIOIssue.unsupported }
        let start=ProcessInfo.processInfo.systemUptime
        let name="Converted-"+UUID().uuidString+"."+format.fileExtension
        let out=try MediaIOOwnedStage.create(in:root,filename:name)
        do {
            let task=Task.detached(priority:.userInitiated) {
                try photoWrite(input.stage.file,to:out.file,format:format,alpha:alpha)
            }
            try await withTaskCancellationHandler(operation:{ try await task.value },onCancel:{task.cancel()})
            try Task.checkCancellation()
            return try publish(out,to:root.appendingPathComponent(name),detail:"\(format.rawValue.uppercased()) · \(input.probe.width)×\(input.probe.height) · SDR sRGB · metadata not copied",started:start)
        } catch {try retireFailed(out,error:error)}
    }
    private nonisolated static func hasAlpha(_ image:CGImage)->Bool {
        switch image.alphaInfo { case .first,.last,.premultipliedFirst,.premultipliedLast,.alphaOnly:return true; default:return false }
    }
    private nonisolated static func photoWrite(_ input:URL,to output:URL,format:MediaIOImageFormat,alpha:MediaIOAlphaPolicy)throws {
        let proof=try autoreleasepool { () throws -> (MediaIOPhotoDimensions,Bool) in
            try Task.checkCancellation()
            guard let source=CGImageSourceCreateWithURL(input as CFURL,nil),CGImageSourceGetCount(source)==1 else { throw MediaIOIssue.unsupported }
            let dims=try imageDimensions(source)
            // Deliberately reject RAW/high-depth/HDR-gain-map inputs rather
            // than silently make an SDR thumbnail or discard auxiliary images.
            let auxiliaries = [kCGImageAuxiliaryDataTypeHDRGainMap,kCGImageAuxiliaryDataTypeDepth,kCGImageAuxiliaryDataTypeDisparity,kCGImageAuxiliaryDataTypePortraitEffectsMatte]
            guard auxiliaries.allSatisfy({ CGImageSourceCopyAuxiliaryDataInfoAtIndex(source,0,$0)==nil }) else { throw MediaIOIssue.unsupported }
            if let type=CGImageSourceGetType(source),let sourceType=UTType(type as String),sourceType.conforms(to:.rawImage) { throw MediaIOIssue.unsupported }
            let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
            guard (props?[kCGImagePropertyDepth] as? Int ?? 8)<=8,
                  let native=CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,
                       kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(dims.width,dims.height),
                       kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
                  native.width==dims.width,native.height==dims.height,native.bitsPerComponent==8,
                  CGImageSourceGetStatusAtIndex(source,0) == .statusComplete else { throw MediaIOIssue.unsupported }
            let keepPlane=hasAlpha(native) && alpha == .preserve
            let info=(keepPlane ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue) | CGBitmapInfo.byteOrder32Big.rawValue
            guard let space=CGColorSpace(name:CGColorSpace.sRGB),
                  let context=CGContext(data:nil,width:dims.width,height:dims.height,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:info) else { throw MediaIOIssue.limit }
            let rect=CGRect(x:0,y:0,width:dims.width,height:dims.height)
            if !keepPlane { context.setFillColor(red:1,green:1,blue:1,alpha:1); context.fill(rect) } else { context.clear(rect) }
            context.draw(native,in:rect)
            // An alpha plane does not mean any pixel is transparent. Check
            // only when the requested output cannot carry alpha, using the
            // existing bounded RGBA bitmap, not a second full-size allocation.
            if keepPlane && !format.admitsAlpha {
                guard let bytes=context.data?.assumingMemoryBound(to:UInt8.self) else{throw MediaIOIssue.failedVerification}
                for y in 0..<dims.height {
                    if y%32==0 {try Task.checkCancellation()}
                    for x in 0..<dims.width where bytes[y*context.bytesPerRow+x*4+3] != 255 {throw MediaIOIssue.alpha}
                }
            }
            let preserve=keepPlane && format.admitsAlpha
            try Task.checkCancellation()
            guard let normalized=context.makeImage(),let writer=CGImageDestinationCreateWithURL(output as CFURL,imageType(format) as CFString,1,nil) else { throw MediaIOIssue.unsupported }
            CGImageDestinationAddImage(writer,normalized,[kCGImagePropertyOrientation:1,kCGImageDestinationLossyCompressionQuality:0.92] as CFDictionary)
            guard CGImageDestinationFinalize(writer) else { throw MediaIOIssue.failedVerification }
            return (dims,preserve)
        }
        try Task.checkCancellation()
        // Input pixels are released before the full output decode.
        try autoreleasepool {
            guard let source=CGImageSourceCreateWithURL(output as CFURL,nil),CGImageSourceGetCount(source)==1,
                let actualType=CGImageSourceGetType(source),actualType as String == imageType(format),
                try imageDimensions(source)==proof.0,
                let decoded=CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
                decoded.width==proof.0.width,decoded.height==proof.0.height,
                CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
                !proof.1 || hasAlpha(decoded) else { throw MediaIOIssue.failedVerification }
        }
        try Task.checkCancellation()
    }

    private struct VideoFacts {
        let asset:AVURLAsset
        let width:Int, height:Int
        let duration:Double
        let videoCodes:[FourCharCode], audioCodes:[FourCharCode]
        let audio:Bool
        let audioChannels:Int
        let transform:CGAffineTransform
        let videoRange:CMTimeRange
        let audioRange:CMTimeRange?
        let hdr:Bool
    }
    private static func fourCC(_ code:FourCharCode)->String {
        let bytes=[UInt8((code>>24)&255),UInt8((code>>16)&255),UInt8((code>>8)&255),UInt8(code&255)]
        return bytes.allSatisfy{ (32...126).contains($0) } ? String(decoding:bytes,as:UTF8.self) : String(format:"0x%08x",code)
    }
    /// Only the privately staged container may supply media bytes. Legacy
    /// reference movies must not trigger reads outside this selected file.
    private nonisolated static func localAsset(_ url:URL) throws -> AVURLAsset {
        // The alias-data-reference option is unavailable on iOS. Keep the
        // supported forbidAll restriction and verify it before any media load.
        let asset=AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true,
            AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
        guard asset.referenceRestrictions == .forbidAll else {throw MediaIOIssue.failedVerification}
        return asset
    }
    private static func videoFacts(_ url:URL,decodeProbe:Bool) async throws -> VideoFacts {
        guard url.isFileURL else {throw MediaIOIssue.badPath}
        let asset=try localAsset(url)
        guard !(try await asset.load(.hasProtectedContent)),try await asset.load(.isReadable) else {throw MediaIOIssue.unsupported}
        let duration=try await asset.load(.duration).seconds
        let tracks=try await asset.load(.tracks),videos=tracks.filter{$0.mediaType == .video},audios=tracks.filter{$0.mediaType == .audio}
        guard duration.isFinite,duration>0,duration<=24*3600,try await asset.load(.isPlayable),videos.count==1,audios.count<=1,
              tracks.count==videos.count+audios.count,let video=videos.first else { throw MediaIOIssue.unsupported }
        let size=try await video.load(.naturalSize), transform=try await video.load(.preferredTransform)
        let displayed=CGRect(origin:.zero,size:size).applying(transform).standardized.size
        guard displayed.width.isFinite,displayed.height.isFinite,let w=Int(exactly:displayed.width),let h=Int(exactly:displayed.height),w>0,h>0 else { throw MediaIOIssue.unsupported }
        let vf=try await video.load(.formatDescriptions), codes=vf.map{CMFormatDescriptionGetMediaSubType($0)}
        guard !codes.isEmpty else { throw MediaIOIssue.unsupported }
        var audioCodes:[FourCharCode]=[]; var audioRange:CMTimeRange?; var channelDescriptions:[Int]=[]
        if let audio=audios.first {
            let formats=try await audio.load(.formatDescriptions)
            audioCodes=formats.map{CMFormatDescriptionGetMediaSubType($0)}
            channelDescriptions=try formats.map { description in
                guard let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(description) else {throw MediaIOIssue.unsupported}
                return Int(asbd.pointee.mChannelsPerFrame)
            }
            audioRange=try await audio.load(.timeRange)
            guard !audioCodes.isEmpty else {throw MediaIOIssue.unsupported}
        }
        guard let channels=MediaIOAudioShape.admittedChannels(channelDescriptions) else{throw MediaIOIssue.unsupported}
        let range=try await video.load(.timeRange)
        let hdr=vf.contains { description in
            let transfer=CMFormatDescriptionGetExtension(description,extensionKey:kCMFormatDescriptionExtension_TransferFunction) as? String ?? ""
            return transfer.contains("2084") || transfer.contains("HLG") || transfer.contains("2100") || CMFormatDescriptionGetMediaSubType(description)==kCMVideoCodecType_HEVCWithAlpha
        }
        if decodeProbe {
            let generator=AVAssetImageGenerator(asset:asset); generator.appliesPreferredTrackTransform=true; generator.maximumSize=CGSize(width:512,height:512)
            _=try await generator.image(at:range.start)
            if !audios.isEmpty {
                let worker=Task.detached(priority:.userInitiated) { try await probePCM(url,expectedChannels:channels) }
                try await withTaskCancellationHandler(operation:{ try await worker.value },onCancel:{worker.cancel()})
            }
        }
        try Task.checkCancellation()
        return .init(asset:asset,width:w,height:h,duration:duration,videoCodes:codes,audioCodes:audioCodes,audio:!audios.isEmpty,audioChannels:channels,transform:transform,videoRange:range,audioRange:audioRange,hdr:hdr)
    }
    private nonisolated static func probePCM(_ url:URL,expectedChannels:Int) async throws {
        guard url.isFileURL else {throw MediaIOIssue.badPath}
        let asset=try localAsset(url)
        guard !(try await asset.load(.hasProtectedContent)),try await asset.load(.isReadable) else {throw MediaIOIssue.unsupported}
        guard let track=try await asset.loadTracks(withMediaType:.audio).first else { throw MediaIOIssue.failedVerification }
        let range=try await track.load(.timeRange)
        // timeRange can begin with an empty edit rather than a media sample.
        // Probe the first actual target mapping, not a guessed later instant.
        // The probe remains bounded to 200 ms and never retimes the source.
        let segments=try await track.load(.segments)
        guard range.isValid,range.start.isNumeric,range.duration.isNumeric,
              range.duration > .zero,segments.count<=30_000 else{throw MediaIOIssue.failedVerification}
        var first:CMTimeRange?
        for segment in segments where !segment.isEmpty {
            try Task.checkCancellation()
            let portion=CMTimeRangeGetIntersection(range,otherRange:segment.timeMapping.target)
            guard portion.isValid,portion.start.isNumeric,portion.duration.isNumeric,portion.duration > .zero else{continue}
            if first.map({portion.start<$0.start}) ?? true {first=portion}
        }
        // Some admitted native tracks have no edit mappings. Preserve the
        // previous direct track-range probe, which must still decode PCM.
        let nonempty=segments.isEmpty ? Optional(range):first
        guard let available=nonempty else{throw MediaIOIssue.failedVerification}
        try Task.checkCancellation()
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM])
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else { throw MediaIOIssue.failedVerification }
        reader.add(output)
        reader.timeRange=CMTimeRange(start:available.start,duration:CMTimeMinimum(available.duration,CMTime(value:1,timescale:5)))
        defer { reader.cancelReading() }
        guard reader.startReading(),let sample=output.copyNextSampleBuffer(),CMSampleBufferGetNumSamples(sample)>0,
              CMSampleBufferGetDataBuffer(sample) != nil,let description=CMSampleBufferGetFormatDescription(sample),
              let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(description),
              Int(asbd.pointee.mChannelsPerFrame)==expectedChannels else { throw MediaIOIssue.failedVerification }
        try Task.checkCancellation()
    }
    private static func fileType(_ container:MediaIOVideoContainer)->AVFileType {
        switch container {case .mov:return .mov;case .mp4:return .mp4;case .m4v:return .m4v}
    }
    private static func matchesRange(_ a:CMTimeRange,_ b:CMTimeRange)->Bool {
        [a.start.seconds,b.start.seconds,a.duration.seconds,b.duration.seconds].allSatisfy{$0.isFinite} && abs(a.start.seconds-b.start.seconds)<=0.1 && abs(a.duration.seconds-b.duration.seconds)<=0.1
    }
    static func convertVideo(_ input:MediaIOInput,container:MediaIOVideoContainer,mode:MediaIOVideoMode,in root:URL) async throws -> MediaIOReceipt {
        guard input.probe.kind == .video else { throw MediaIOIssue.unsupported }
        let start=ProcessInfo.processInfo.systemUptime
        let source=try await videoFacts(input.stage.file,decodeProbe:false)
        // First candidate is SDR, single video / zero or one audio. Reject
        // known HDR/alpha and >UHD transcodes rather than alter them silently.
        if mode != .remux { guard !source.hdr,max(source.width,source.height)<=3840,min(source.width,source.height)<=2160 else {throw MediaIOIssue.unsupported} }
        let preset:String
        switch mode {case .remux:preset=AVAssetExportPresetPassthrough;case .h264:preset=AVAssetExportPresetHighestQuality;case .hevc:preset=AVAssetExportPresetHEVCHighestQuality}
        let type=fileType(container)
        guard let session=AVAssetExportSession(asset:source.asset,presetName:preset), session.supportedFileTypes.contains(type) else { throw MediaIOIssue.unsupported }
        let name="Converted-"+UUID().uuidString+"."+container.rawValue
        let out=try MediaIOOwnedStage.create(in:root,filename:name)
        do {
            session.shouldOptimizeForNetworkUse=false
            try await session.export(to:out.file,as:type)
            try Task.checkCancellation()
            let actual=try await videoFacts(out.file,decodeProbe:true)
            guard source.width==actual.width,source.height==actual.height,source.audio==actual.audio,MediaIOAudioShape.preserves(source:source.audioChannels,output:actual.audioChannels),
                  abs(source.duration-actual.duration)<=0.1,matchesRange(source.videoRange,actual.videoRange),
                  source.audioRange.map({ a in actual.audioRange.map({matchesRange(a,$0)}) ?? false }) ?? true else { throw MediaIOIssue.failedVerification }
            switch mode {
            case .remux: guard Set(source.videoCodes)==Set(actual.videoCodes),Set(source.audioCodes)==Set(actual.audioCodes),source.transform==actual.transform else { throw MediaIOIssue.failedVerification }
            case .h264: guard actual.videoCodes.allSatisfy({$0==kCMVideoCodecType_H264}) else { throw MediaIOIssue.failedVerification }
            case .hevc: guard actual.videoCodes.allSatisfy({$0==kCMVideoCodecType_HEVC}) else { throw MediaIOIssue.failedVerification }
            }
            try Task.checkCancellation()
            return try publish(out,to:root.appendingPathComponent(name),detail:"\(container.rawValue.uppercased()) · \(actual.videoCodes.map(fourCC).joined(separator:", ")) · \(actual.width)×\(actual.height) · \(actual.audioChannels) audio channels · initial picture and any audio readback; not a full-stream integrity scan",started:start)
        } catch {try retireFailed(out,error:error)}
    }
}
