// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import Vision
@preconcurrency import CoreGraphics
import CoreImage
import CoreVideo
import ImageIO
import EditingCore

struct VideoSubjectRequest:Identifiable {
    let clip:Clip
    let asset:MediaAsset
    var id:UUID {clip.id}
}

/// Offline, serial source-frame analysis. Only the current frame and prior
/// lightweight observation are retained. The immutable result is a separate
/// grayscale video on the exact source clock, not a baked foreground copy.
enum VideoSubjectMatte {
    struct Seed:Sendable {
        let image:CGImage
        let actual:CMTime
    }
    enum Issue:LocalizedError {
        case unsupported, source, lost(Double), writer, backgroundTooShort
        var errorDescription:String? {
            switch self {
            case .unsupported: return "Subject cutout supports forward video clips up to 30 seconds with right-angle orientation. Remove chroma key, repair and timed effects first."
            case .source: return "The selected source frames could not be decoded at their exact times."
            case .lost(let seconds): return String(format:"Selected subject was lost or ambiguous at %.2f seconds. No partial cutout was applied. Split the clip at the loss and try again.",seconds)
            case .writer: return "The subject matte could not be saved."
            case .backgroundTooShort: return String(localized:"Choose a photo or a video at least as long as the edited clip.")
            }
        }
    }

    static func supported(_ clip:Clip,asset:MediaAsset)->Bool {
        asset.kind == .video && !clip.reversed && clip.sourceDurationTicks>0 &&
        clip.sourceDurationTicks<=SubjectMatte.maximumDurationTicks &&
        clip.chromaKey==nil && clip.cleanPlate==nil && !clip.hasPictureEffects
    }

    private struct Reader {
        let owner:AVAssetReader
        let output:AVAssetReaderTrackOutput
        let range:CMTimeRange
        let orientation:CGImagePropertyOrientation
        let rawSize:CGSize
        let matteSize:CGSize
    }

    private static func open(_ url:URL,clip:Clip) async throws->Reader {
        let asset=AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        let tracks=try await asset.loadTracks(withMediaType:.video)
        guard tracks.count==1,let track=tracks.first else{throw Issue.source}
        let transform=try await track.load(.preferredTransform)
        let raw=try await track.load(.naturalSize)
        // Reject mirrors/arbitrary transforms until independently qualified.
        guard let cardinal=PrivacyPlateOrientation.cardinal(a:Double(transform.a),b:Double(transform.b),
                                                             c:Double(transform.c),d:Double(transform.d)),
              let w=Int(exactly:raw.width),let h=Int(exactly:raw.height),
              w>0,h>0,w<=4096,h<=4096 else{throw Issue.unsupported}
        let orientation:CGImagePropertyOrientation
        switch cardinal {case .up:orientation = .up;case .right:orientation = .right;case .down:orientation = .down;case .left:orientation = .left}
        let scale=min(1,512/Double(max(w,h)))
        let mw=max(2,Int((Double(w)*scale/2).rounded(.down))*2)
        let mh=max(2,Int((Double(h)*scale/2).rounded(.down))*2)
        let range=CMTimeRange(start:CMTime(value:clip.sourceStartTicks,timescale:Project.timescale),
                              duration:CMTime(value:clip.sourceDurationTicks,timescale:Project.timescale))
        let actual=try await track.load(.timeRange)
        guard CMTimeRangeEqual(CMTimeRangeGetIntersection(actual, otherRange: range),range) else{throw Issue.source}
        let reader=try AVAssetReader(asset:asset)
        reader.timeRange=range
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData=false
        guard reader.canAdd(output) else{throw Issue.source}
        reader.add(output)
        guard reader.startReading() else{throw reader.error ?? Issue.source}
        return .init(owner:reader,output:output,range:range,orientation:orientation,rawSize:raw,matteSize:CGSize(width:mw,height:mh))
    }

    private static func normalize(_ image:CIImage)->CIImage {
        image.transformed(by:CGAffineTransform(translationX:-image.extent.minX,y:-image.extent.minY))
    }
    private static func inverse(_ o:CGImagePropertyOrientation)->CGImagePropertyOrientation {
        switch o {case .right:return .left;case .left:return .right;default:return o}
    }
    private static func upright(_ pixel:CVPixelBuffer,reader:Reader,context:CIContext)throws->CGImage {
        guard CVPixelBufferGetWidth(pixel)==Int(reader.rawSize.width),CVPixelBufferGetHeight(pixel)==Int(reader.rawSize.height) else{throw Issue.source}
        let raw=CIImage(cvPixelBuffer:pixel)
        let bounded=raw.transformed(by:CGAffineTransform(scaleX:reader.matteSize.width/raw.extent.width,
                                                          y:reader.matteSize.height/raw.extent.height))
        let display=normalize(bounded.oriented(reader.orientation))
        guard let image=context.createCGImage(display,from:display.extent) else{throw Issue.source}
        return image
    }

    @MainActor static func seed(_ request:VideoSubjectRequest) async throws->Seed {
        guard supported(request.clip,asset:request.asset),
              try await SourcePixelGeometry.dimensions(for:request.asset) != nil else{throw Issue.unsupported}
        let url=try MediaPipeline.mediaURL(for:request.asset),clip=request.clip
        let worker=Task.detached(priority:.userInitiated) {
            let input=try await open(url,clip:clip);defer{input.owner.cancelReading()}
            try Task.checkCancellation()
            guard let sample=input.output.copyNextSampleBuffer(),let pixel=CMSampleBufferGetImageBuffer(sample) else{throw Issue.source}
            let pts=CMSampleBufferGetPresentationTimeStamp(sample)
            // The first presented frame must begin exactly at the chosen
            // source boundary. Refuse sub-frame trims rather than shift alpha.
            guard pts==input.range.start else{throw Issue.source}
            let context=CIContext(options:[.cacheIntermediates:false])
            return Seed(image:try upright(pixel,reader:input,context:context),actual:pts)
        }
        return try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
    }

    private static func visionRect(_ r:UnitRegion)->CGRect {
        CGRect(x:r.x,y:1-r.y-r.height,width:r.width,height:r.height)
    }
    private static func region(_ box:CGRect)->UnitRegion? {
        let x=max(0,box.minX),y=max(0,1-box.maxY),right=min(1,box.maxX),bottom=min(1,1-box.minY)
        return UnitRegion(x:x,y:y,width:min(right-x,1-x),height:min(bottom-y,1-y))
    }

    @MainActor static func build(_ request:VideoSubjectRequest,point:CGPoint,reviewed:CMTime,to destination:URL,
                                 progress:@escaping @MainActor @Sendable (Double)->Void) async throws {
        guard supported(request.clip,asset:request.asset) else{throw Issue.unsupported}
        let url=try MediaPipeline.mediaURL(for:request.asset),clip=request.clip
        let worker=Task.detached(priority:.userInitiated) {
            let input=try await open(url,clip:clip)
            defer{input.owner.cancelReading()}
            let context=CIContext(options:[.cacheIntermediates:false])
            let matteContext=CIContext(options:[.cacheIntermediates:false,.workingColorSpace:NSNull(),.outputColorSpace:NSNull()])
            let writer=try AVAssetWriter(outputURL:destination,fileType:.mov)
            let encoder=AVAssetWriterInput(mediaType:.video,outputSettings:[
                AVVideoCodecKey:AVVideoCodecType.h264,
                AVVideoWidthKey:Int(input.matteSize.width),AVVideoHeightKey:Int(input.matteSize.height),
                AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:2_000_000,AVVideoMaxKeyFrameIntervalKey:30]
            ])
            encoder.expectsMediaDataInRealTime=false
            let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:encoder,sourcePixelBufferAttributes:[
                kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String:Int(input.matteSize.width),kCVPixelBufferHeightKey as String:Int(input.matteSize.height),
                kCVPixelBufferIOSurfacePropertiesKey as String:[:]
            ])
            guard writer.canAdd(encoder) else{throw Issue.writer}
            writer.add(encoder)
            guard writer.startWriting() else{throw writer.error ?? Issue.writer}
            writer.startSession(atSourceTime:.zero)
            var finished=false
            defer {if !finished {writer.cancelWriting();try? FileManager.default.removeItem(at:destination)}}
            guard let pool=adaptor.pixelBufferPool else{throw Issue.writer}
            let sequence=VNSequenceRequestHandler()
            var tracker:VNTrackObjectRequest?
            var prior:SubjectObservation?
            var last:CMTime?
            var lastFrameEnd:CMTime?
            var count=0
            let end=CMTimeRangeGetEnd(input.range)
            while let sample=input.output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let pts=CMSampleBufferGetPresentationTimeStamp(sample)
                guard pts.isNumeric,pts>=input.range.start,pts<end,
                      last.map({pts>$0}) ?? (pts==reviewed && pts==input.range.start),
                      count<1800,let raw=CMSampleBufferGetImageBuffer(sample) else{throw Issue.source}
                let elapsed=(pts-input.range.start).seconds
                let image=try autoreleasepool{try upright(raw,reader:input,context:context)}
                let inference:MagneticCutout
                do {inference=try await MagneticCutout(image:image)}
                catch is CancellationError{throw CancellationError()}
                catch{throw Issue.lost(elapsed)}
                let grid=try await inference.associationGrid()
                let current:SubjectObservation
                if let previous=prior,let tracker {
                    try autoreleasepool {try sequence.perform([tracker],on:image,orientation:.up)}
                    guard let observed=tracker.results?.first as? VNDetectedObjectObservation,
                          let prediction=region(observed.boundingBox),
                          let match=grid.associate(previous:previous,predicted:prediction,confidence:Double(observed.confidence))
                    else{throw Issue.lost(elapsed)}
                    current=match
                    // Re-anchor the same tracker to the uniquely associated
                    // contour, never to the previous frame's numeric label.
                    tracker.inputObservation=VNDetectedObjectObservation(boundingBox:visionRect(match.region))
                } else {
                    guard let selected=grid.select(x:point.x,y:point.y) else{throw Issue.lost(elapsed)}
                    current=selected
                    let tracking=VNTrackObjectRequest(detectedObjectObservation:VNDetectedObjectObservation(boundingBox:visionRect(selected.region)))
                    tracking.trackingLevel = .accurate
                    try autoreleasepool {try sequence.perform([tracking],on:image,orientation:.up)}
                    guard let result=tracking.results?.first as? VNDetectedObjectObservation,result.confidence>=0.6
                    else{throw Issue.lost(elapsed)}
                    tracking.inputObservation=result;tracker=tracking
                }
                let soft=try await inference.mask(forFrameLabel:current.label)
                let rawMask=normalize(soft.oriented(inverse(input.orientation)))
                guard rawMask.extent.size==input.matteSize else{throw Issue.source}
                let deadline=ContinuousClock().now.advanced(by:.seconds(15))
                while !encoder.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    guard writer.status == .writing,ContinuousClock().now<deadline else{throw writer.error ?? Issue.writer}
                    try await Task.sleep(for:.milliseconds(5))
                }
                var buffer:CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==kCVReturnSuccess,let destinationBuffer=buffer else{throw Issue.writer}
                // The grayscale coverage is not color-corrected. Opaque
                // black/white and soft intermediate values reach the codec.
                autoreleasepool {
                    matteContext.render(rawMask,to:destinationBuffer,bounds:rawMask.extent,colorSpace:nil)
                }
                guard adaptor.append(destinationBuffer,withPresentationTime:pts-input.range.start) else{throw writer.error ?? Issue.writer}
                count+=1;prior=current;last=pts
                let duration=CMSampleBufferGetDuration(sample)
                lastFrameEnd=duration.isNumeric && duration > .zero ? pts+duration : nil
                if count.isMultiple(of:6) {await progress(min(0.99,elapsed/input.range.duration.seconds))}
            }
            guard input.owner.status == .completed,count>=2,let lastFrameEnd,lastFrameEnd>=end else{throw input.owner.error ?? Issue.source}
            try Task.checkCancellation()
            writer.endSession(atSourceTime:input.range.duration)
            encoder.markAsFinished()
            await writer.finishWriting()
            try Task.checkCancellation()
            guard writer.status == .completed else{throw writer.error ?? Issue.writer}
            finished=true;await progress(1)
        }
        return try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
    }
}
