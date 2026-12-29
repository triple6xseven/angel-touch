// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
import Vision
import CryptoKit
import EditingCore

/// Local source analysis, independent of the shared scalar evidence tape.
/// Results are proposals only. The caller must protect its project epoch and
/// selected clip on return and revalidate the original before Apply.
@MainActor
enum SmartReframeScan {
    private struct Failure:LocalizedError {
        let message:String
        var errorDescription:String?{message}
    }
    private nonisolated static let evidenceEngine="vision-local-face-human-attention-rectangles-v1"
    struct Result:Sendable {
        let plan:SmartReframePlan
        let observationCount,requestedCount,unavailableCount:Int
        let elapsedSeconds:Double
        let largestThumbnailRGBABytes:Int
        /// Source stat stamp and actual plan version; no media pixels retained.
        let sourceKey:EvidenceCache.Key
        let requestEpoch:UUID
    }

    static func scan(asset:MediaAsset,clip:Clip,requestEpoch:UUID,progress:MediaScanProgressSink?=nil) async throws->Result {
        try Task.checkCancellation()
        guard asset.kind == .video,asset.id==clip.assetID,!clip.reversed,
              clip.sourceStartTicks>=0,clip.sourceDurationTicks>0,
              clip.sourceDurationTicks<=SmartReframeSampling.maximumDuration,
              !clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks).overflow,
              clip.sourceStartTicks+clip.sourceDurationTicks<=asset.durationTicks else {
            throw Failure(message:"Choose a forward video interval of at most 120 seconds for Smart Reframe.")
        }
        let url=try MediaPipeline.mediaURL(for:asset)
        guard let key=EvidenceCache.key(for:url,assetID:asset.id,startTicks:0,durationTicks:1) else {
            throw Failure(message:"The private original could not be verified.")
        }
        let worker=Task.detached(priority:.userInitiated) {
            try await collect(url:url,assetID:asset.id,key:key,start:clip.sourceStartTicks,
                              duration:clip.sourceDurationTicks,requestEpoch:requestEpoch,progress:progress)
        }
        let result=try await withTaskCancellationHandler(operation:{try await worker.value},onCancel:{worker.cancel()})
        try Task.checkCancellation()
        guard EvidenceCache.key(for:url,assetID:asset.id,startTicks:0,durationTicks:1)==key else {
            throw Failure(message:"The source changed during analysis.")
        }
        return result
    }

    /// Reuse the whole-file identity pattern in CutDesk; the caller separately
    /// checks its live project history, selection, request epoch and plan revision.
    static func sourceIsCurrent(_ result:Result,asset:MediaAsset,requestEpoch:UUID)throws->Bool {
        guard asset.id==result.plan.source.assetID,asset.kind == .video,requestEpoch==result.requestEpoch else{return false}
        let url=try MediaPipeline.mediaURL(for:asset)
        return EvidenceCache.key(for:url,assetID:asset.id,startTicks:0,durationTicks:1)==result.sourceKey
    }

    /// Reopened reviews have no ephemeral scan Result or request epoch.
    /// Compare the persisted descriptor to fresh private-original metadata
    /// and actual track facts without restarting Vision or claiming a content
    /// hash. The host must still validate its own epoch, clip and graph after
    /// this suspension and immediately before saving.
    static func revalidateRestored(_ plan:SmartReframePlan,asset:MediaAsset) async throws->Bool {
        try Task.checkCancellation()
        let source=plan.source
        guard plan.isValid,source.evidenceEngine==evidenceEngine,source.evidenceVersion==1,
              asset.id==source.assetID,asset.kind == .video,
              let range=source.range,range.upperBound<=asset.durationTicks,
              source.durationTicks<=SmartReframeSampling.maximumDuration else{return false}
        let url=try MediaPipeline.mediaURL(for:asset)
        guard let key=EvidenceCache.key(for:url,assetID:asset.id,startTicks:0,durationTicks:1),
              try sourceIdentity(key)==source.fileIdentity else{return false}
        let actual=try await verifiedSource(av:localAsset(url),assetID:asset.id,key:key,
                                            start:source.startTick,duration:source.durationTicks)
        try Task.checkCancellation()
        return actual==source && EvidenceCache.key(for:url,assetID:asset.id,startTicks:0,durationTicks:1)==key
    }

    private nonisolated static func localAsset(_ url:URL)->AVURLAsset {
        AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true,
            AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
    }

    private nonisolated static func sourceIdentity(_ key:EvidenceCache.Key)throws->String {
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        let stamp=try encoder.encode(key)
        return SHA256.hash(data:stamp).map{String(format:"%02x",$0)}.joined()
    }

    private nonisolated static func verifiedSource(av:AVURLAsset,assetID:UUID,key:EvidenceCache.Key,
                                                   start:Int64,duration:Int64) async throws->SmartReframeSource {
        try Task.checkCancellation()
        guard key.assetID==assetID,start>=0,duration>0,duration<=SmartReframeSampling.maximumDuration,
              !start.addingReportingOverflow(duration).overflow else {throw Failure(message:"Invalid source interval.")}
        guard av.referenceRestrictions == .forbidAll,!(try await av.load(.hasProtectedContent)),
              try await av.load(.isReadable) else{throw Failure(message:"The local video is not readable.")}
        let tracks=try await av.loadTracks(withMediaType:.video)
        guard tracks.count==1,let track=tracks.first else{throw Failure(message:"Smart Reframe requires exactly one video track.")}
        let natural=try await track.load(.naturalSize),transform=try await track.load(.preferredTransform)
        let formats=try await track.load(.formatDescriptions),range=try await track.load(.timeRange)
        let from=CMTime(value:start,timescale:Project.timescale),to=CMTime(value:start+duration,timescale:Project.timescale)
        guard range.isValid,range.start<=from,CMTimeRangeGetEnd(range)>=to,
              let nw=Int(exactly:Double(natural.width)),let nh=Int(exactly:Double(natural.height)),
              (1...16384).contains(nw),(1...16384).contains(nh) else{throw Failure(message:"The selected video geometry or interval is unsupported.")}
        func cardinal(_ v:CGFloat)->Int? {
            guard v.isFinite,abs(v-v.rounded())<1e-6,abs(v.rounded())<=1 else{return nil}
            return Int(v.rounded())
        }
        guard let a=cardinal(transform.a),let b=cardinal(transform.b),let c=cardinal(transform.c),let d=cardinal(transform.d),
              transform.tx.isFinite,transform.ty.isFinite,abs(a)+abs(b)==1,abs(c)+abs(d)==1,
              abs(a)+abs(c)==1,abs(b)+abs(d)==1,!formats.isEmpty else {
            throw Failure(message:"Smart Reframe requires a cardinal display orientation.")
        }
        for f in formats {
            let pixels=CMVideoFormatDescriptionGetDimensions(f)
            let aperture=CMVideoFormatDescriptionGetCleanAperture(f,originIsAtTopLeft:true)
            let presented=CMVideoFormatDescriptionGetPresentationDimensions(f,usePixelAspectRatio:true,useCleanAperture:true)
            guard Int(pixels.width)==nw,Int(pixels.height)==nh,
                  abs(aperture.minX)<1e-6,abs(aperture.minY)<1e-6,
                  abs(aperture.width-natural.width)<1e-6,abs(aperture.height-natural.height)<1e-6,
                  abs(presented.width-natural.width)<1e-6,abs(presented.height-natural.height)<1e-6 else {
                throw Failure(message:"Non-square or variable-aperture media requires manual framing.")
            }
        }
        let width=a==0 ? nh:nw,height=a==0 ? nw:nh
        let identity=try sourceIdentity(key)
        let source=SmartReframeSource(assetID:assetID,fileIdentity:identity,orientation:"\(a),\(b),\(c),\(d)",
                                      width:width,height:height,startTick:start,durationTicks:duration,evidenceEngine:evidenceEngine)
        guard source.range != nil else {throw Failure(message:"Invalid source identity.")}
        return source
    }

    private nonisolated static func collect(url:URL,assetID:UUID,key:EvidenceCache.Key,start:Int64,duration:Int64,
                                             requestEpoch:UUID,progress:MediaScanProgressSink?) async throws->Result {
        let begun=ProcessInfo.processInfo.systemUptime
        func verify() throws {
            try Task.checkCancellation()
            guard EvidenceCache.key(for:url,assetID:assetID,startTicks:0,durationTicks:1)==key else {
                throw Failure(message:"The original changed during Smart Reframe.")
            }
        }
        try verify()
        let av=localAsset(url)
        let source=try await verifiedSource(av:av,assetID:assetID,key:key,start:start,duration:duration)
        let from=CMTime(value:start,timescale:Project.timescale),to=CMTime(value:start+duration,timescale:Project.timescale)
        try verify()
        let gen=AVAssetImageGenerator(asset:av)
        gen.appliesPreferredTrackTransform=true;gen.maximumSize=CGSize(width:512,height:512)
        defer{gen.cancelAllCGImageGeneration()}
        guard let windows=SmartReframeSampling.windows(startTick:start,durationTicks:duration) else {
            throw Failure(message:"The selected interval cannot be sampled.")
        }
        let count=windows.count
        var observations:[SmartReframeObservation]=[],unavailable=0,largest=0
        var previousGrid:[UInt8]?=nil,previousTick:Int64?=nil,gap=false
        var meter=MediaBinProgress(title:"Analyzing local composition",total:count,sink:progress)
        for (i,window) in windows.enumerated() {
            try verify()
            let lo=window.startTick,hi=window.endTick
            let time=CMTime(value:window.requestedTick,timescale:Project.timescale)
            gen.requestedTimeToleranceBefore=CMTime(value:window.toleranceBefore,timescale:Project.timescale)
            gen.requestedTimeToleranceAfter=CMTime(value:window.toleranceAfter,timescale:Project.timescale)
            let frame:(image:CGImage,actualTime:CMTime)
            do {
                frame=try await withTaskCancellationHandler(operation:{try await gen.image(at:time)},onCancel:{gen.cancelAllCGImageGeneration()})
            } catch {
                try Task.checkCancellation();unavailable+=1;gap=true;previousGrid=nil;meter.report(i+1);continue
            }
            try verify()
            guard frame.actualTime.isNumeric,frame.actualTime.epoch==0,frame.actualTime>=from,frame.actualTime<to,
                  frame.image.width>0,frame.image.height>0,frame.image.width<=512,frame.image.height<=512 else {
                unavailable+=1;gap=true;previousGrid=nil;meter.report(i+1);continue
            }
            let pts=SmartReframePTS(value:frame.actualTime.value,timescale:frame.actualTime.timescale)
            guard let tick=pts.tick,tick>=lo,tick<hi,previousTick.map({$0<tick}) ?? true else {
                unavailable+=1;gap=true;previousGrid=nil;meter.report(i+1);continue
            }
            largest=max(largest,frame.image.width*frame.image.height*4)
            let analysis:Analysis
            do {analysis=try autoreleasepool{try inspect(frame.image,previous:previousGrid)}}
            catch {try Task.checkCancellation();unavailable+=1;gap=true;previousGrid=nil;meter.report(i+1);continue}
            try Task.checkCancellation()
            observations.append(.init(pts:pts,candidates:analysis.candidates,insets:analysis.insets,
                discontinuityBefore:gap || analysis.possibleCut))
            previousGrid=analysis.grid;previousTick=tick;gap=false
            meter.report(i+1)
        }
        try verify()
        guard let plan=SmartReframePlan.make(source:source,observations:observations,epoch:requestEpoch) else{
            throw Failure(message:"Smart Reframe evidence could not be validated.")
        }
        return .init(plan:plan,observationCount:observations.count,requestedCount:count,unavailableCount:unavailable,
            elapsedSeconds:ProcessInfo.processInfo.systemUptime-begun,largestThumbnailRGBABytes:largest,
            sourceKey:key,requestEpoch:requestEpoch)
    }

    private struct Analysis {
        let candidates:[SmartReframeCandidate],insets:[SmartReframeInset],grid:[UInt8],possibleCut:Bool
    }
    private nonisolated static func upright(_ rect:CGRect)->UnitRegion? {
        // Vision uses lower-left normalized coordinates on the already upright image.
        let x=Double(rect.minX),y=1-Double(rect.maxY),w=Double(rect.width),h=Double(rect.height)
        guard x>=(-1e-6),y>=(-1e-6),x+w<=1.000001,y+h<=1.000001 else{return nil}
        return UnitRegion(x:max(0,x),y:max(0,y),width:min(w,1-max(0,x)),height:min(h,1-max(0,y)))
    }
    /// Internal so the standalone native fixture can exercise this exact
    /// production raster instead of implementing a second pixel path.
    nonisolated static func raster(_ image:CGImage)throws->[UInt8] {
        let size=16
        var values=[UInt8](repeating:0,count:size*size)
        let ok=values.withUnsafeMutableBytes{raw->Bool in
            guard let context=CGContext(data:raw.baseAddress,width:size,height:size,bitsPerComponent:8,bytesPerRow:size,
                                         space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else{return false}
            context.interpolationQuality = .low
            context.draw(image,in:CGRect(x:0,y:0,width:size,height:size))
            return true
        }
        guard ok else{throw Failure(message:"Could not rasterize the composition witness.")}
        return values
    }
    private nonisolated static func inspect(_ image:CGImage,previous:[UInt8]?)throws->Analysis {
        let handler=VNImageRequestHandler(cgImage:image,orientation:.up)
        let faces=VNDetectFaceRectanglesRequest()
        try handler.perform([faces])
        let faceRows=(faces.results ?? []).compactMap{observation->SmartReframeCandidate? in
            guard let r=upright(observation.boundingBox),observation.confidence.isFinite else{return nil}
            return .init(region:r,kind:.face,confidence:Double(observation.confidence))
        }
        var subjects=faceRows
        if SmartReframeDetectorPolicy.needsFallback(after:subjects) {
            let people=VNDetectHumanRectanglesRequest();people.upperBodyOnly=false
            try handler.perform([people])
            subjects+=(people.results ?? []).compactMap{observation in
                guard let r=upright(observation.boundingBox),observation.confidence.isFinite else{return nil}
                return .init(region:r,kind:.person,confidence:Double(observation.confidence))
            }
        }
        if SmartReframeDetectorPolicy.needsFallback(after:subjects) {
            let saliency=VNGenerateAttentionBasedSaliencyImageRequest()
            try handler.perform([saliency])
            subjects+=(saliency.results?.first?.salientObjects ?? []).compactMap{observation in
                guard let r=upright(observation.boundingBox),observation.confidence.isFinite else{return nil}
                return .init(region:r,kind:.saliency,confidence:Double(observation.confidence))
            }
        }
        // Never use arbitrary Vision array order as a semantic ranking.
        subjects.sort{l,r in
            if l.confidence != r.confidence{return l.confidence>r.confidence}
            if l.region.x != r.region.x{return l.region.x<r.region.x}
            return l.region.y<r.region.y
        }
        let grid=try raster(image)
        let changes=previous.map{p in zip(p,grid).map{abs(Double($0.0)-Double($0.1))/255}}
        let overall=changes.map{$0.reduce(0,+)/Double($0.count)} ?? 0
        var insets:[SmartReframeInset]=[]
        if !SmartReframeDetectorPolicy.needsFallback(after:faceRows) {
            let rectangles=VNDetectRectanglesRequest();rectangles.maximumObservations=6
            rectangles.minimumConfidence=0.70
            try handler.perform([rectangles])
            for box in rectangles.results ?? [] {
                guard let area=upright(box.boundingBox),area.width*area.height>=0.015,area.width*area.height<=0.30,
                      abs(box.topLeft.y-box.topRight.y)<0.02,abs(box.bottomLeft.y-box.bottomRight.y)<0.02,
                      abs(box.topLeft.x-box.bottomLeft.x)<0.02,abs(box.topRight.x-box.bottomRight.x)<0.02,
                      let face=SmartReframeDetectorPolicy.insetFaceEnvelope(in:area,candidates:faceRows) else{continue}
                var inside=0.0,outside=0.0,ni=0,no=0
                if let changes {
                    for i in changes.indices {
                        let x=(Double(i%16)+0.5)/16,y=(Double(i/16)+0.5)/16
                        if x>=area.x,x<=area.x+area.width,y>=area.y,y<=area.y+area.height {inside+=changes[i];ni+=1}
                        else{outside+=changes[i];no+=1}
                    }
                }
                insets.append(.init(region:area,face:face,rectangleConfidence:Double(box.confidence),
                    localChange:ni>=3 ? inside/Double(ni):nil,outsideChange:no>=3 ? outside/Double(no):nil))
            }
        }
        return .init(candidates:Array(subjects.prefix(8)),insets:Array(insets.prefix(6)),grid:grid,possibleCut:overall>0.40)
    }
}
