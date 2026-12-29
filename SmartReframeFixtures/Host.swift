// SPDX-License-Identifier: MIT
import SwiftUI
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import CryptoKit
import Darwin
import EditingCore

@main struct SmartReframeFixtureApp:App {
    var body:some Scene { WindowGroup { ReframeFixtureView() } }
}

private struct ReframeFixtureView:View {
    @State private var started=false
    @State private var status="Preparing Smart Reframe synthetic fixture"
    var body:some View {
        Text(status).padding().task {
            guard !started else{return};started=true
            let receipt=await SmartReframeQualification.run()
            status=receipt["ok"] as? Bool == true ? "Smart Reframe passed" : "Smart Reframe failed"
            if let folder=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask).first,
               let data=try? JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]) {
                try? data.write(to:folder.appendingPathComponent("smart-reframe-receipt.json"),options:.atomic)
            }
        }
    }
}

@MainActor private enum SmartReframeQualification {
    private struct Failure:LocalizedError {let message:String;var errorDescription:String?{message}}
    private static func check(_ condition:Bool,_ message:String)throws {if !condition{throw Failure(message:message)}}
    private static let width=640,height=360,frames=60
    private static let markerColors:[[Int]]=[[235,16,16],[22,220,22],[16,18,235],[234,228,16]]
    private static func center(_ frame:Int)->Double {0.35+0.12*Double(frame)/59}
    private static func markers(_ frame:Int)->[(Double,Double)] {
        let x=center(frame),y=0.5
        return [(x-0.045,y-0.10),(x+0.045,y-0.10),(x-0.045,y+0.10),(x+0.045,y+0.10)]
    }
    private static func hash(_ url:URL)throws->String {
        let handle=try FileHandle(forReadingFrom:url);defer{try? handle.close()}
        var h=SHA256();while let d=try handle.read(upToCount:1024*1024),!d.isEmpty{h.update(data:d)}
        return h.finalize().map{String(format:"%02x",$0)}.joined()
    }
    private static func highWater()->Int64 {
        var usage=rusage();return getrusage(RUSAGE_SELF,&usage)==0 ? Int64(usage.ru_maxrss):0
    }

    /// The authored targets are deliberately not faces. Vision evidence and
    /// the independent, known-target graph oracle are separate receipts.
    private static func writeMovie(_ url:URL,transform:CGAffineTransform = .identity,frameCount:Int=60,quadrants:Bool=false) async throws {
        let writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,
            AVVideoWidthKey:width,AVVideoHeightKey:height,AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:1_500_000]])
        input.transform=transform
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
        try check(writer.canAdd(input),"fixture writer input");writer.add(input)
        try check(writer.startWriting(),"fixture writer start");writer.startSession(atSourceTime:.zero)
        var finished=false;defer{if !finished && writer.status == .writing{writer.cancelWriting()}}
        guard let pool=adaptor.pixelBufferPool else{throw Failure(message:"fixture buffer pool")}
        for i in 0..<frameCount {
            try Task.checkCancellation()
            let deadline=ProcessInfo.processInfo.systemUptime+10
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation();try check(writer.status == .writing && ProcessInfo.processInfo.systemUptime<deadline,"fixture writer stalled")
                try await Task.sleep(nanoseconds:5_000_000)
            }
            var buffer:CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&buffer)==kCVReturnSuccess,let buffer,
                  CVPixelBufferLockBaseAddress(buffer,[])==kCVReturnSuccess else{throw Failure(message:"fixture buffer allocation")}
            do {
                defer{CVPixelBufferUnlockBaseAddress(buffer,[])}
                guard let p=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self)else{throw Failure(message:"fixture pixels")}
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {for x in 0..<width {
                    let o=y*stride+x*4
                    let gray:UInt8=quadrants ? (y<height/2 ? (x<width/2 ? 32:90):(x<width/2 ? 160:230)):36
                    p[o]=gray;p[o+1]=gray;p[o+2]=gray;p[o+3]=255
                }}
                for (j,m) in markers(i).enumerated() {
                    let cx=Int(m.0*Double(width)),cy=Int(m.1*Double(height)),c=markerColors[j]
                    for y in (cy-8)...(cy+8){for x in (cx-8)...(cx+8){
                        let o=y*stride+x*4;p[o]=UInt8(c[2]);p[o+1]=UInt8(c[1]);p[o+2]=UInt8(c[0]);p[o+3]=255
                    }}
                }
            }
            try check(adaptor.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:30)),"fixture frame append")
        }
        input.markAsFinished()
        writer.endSession(atSourceTime:CMTime(value:Int64(frameCount),timescale:30))
        await writer.finishWriting()
        try check(writer.status == .completed,"fixture writer finish");finished=true
    }

    /// Read actual output pixels at the expected marker locations with a small
    /// neighborhood for quantization/codec tolerance. Four distinct marker
    /// colors must be present in each checked output frame.
    private static func markerPresent(_ image:CGImage,x:Double,y:Double,color:[Int])throws->Bool {
        let px=Int(x*Double(image.width)),py=Int(y*Double(image.height))
        for dy in [-8,0,8] {for dx in [-8,0,8] {
            let xx=px+dx,yy=py+dy
            guard xx>=0,yy>=0,xx<image.width,yy<image.height,
                  let pixel=image.cropping(to:CGRect(x:xx,y:yy,width:1,height:1)) else{continue}
            var data=[UInt8](repeating:0,count:4)
            let ok=data.withUnsafeMutableBytes{raw->Bool in
                guard let c=CGContext(data:raw.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,
                    space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue) else{return false}
                c.draw(pixel,in:CGRect(x:0,y:0,width:1,height:1));return true
            }
            if ok,zip(data.prefix(3),color).allSatisfy({abs(Int($0.0)-$0.1)<55}){return true}
        }}
        return false
    }

    private static func expectedMarkers(at tick:Int64,project:Project,plan:SmartReframePlan)throws->[(Double,Double)] {
        guard let c=project.clips.first(where:{$0.timeMap.map{tick >= $0.timelineStart && tick < $0.timelineEnd} ?? false}),
              let st=c.timeMap?.sourceSample(atTimelineTick:tick),
              let viewport=plan.decision(clip:c,timelineTick:tick,currentSource:plan.source)?.crop else {
            throw Failure(message:"source sample missing")
        }
        let index=min(frames-1,Int(st/20))
        return markers(index).map{m in ((m.0-viewport.x)/viewport.width,(m.1-viewport.y)/viewport.height)}
    }

    /// Independent serial decode of every authored output picture, not just
    /// image-generator seeks. Never retain a decoded frame beyond its check.
    private static func checkCompleteExport(_ url:URL,project:Project,plan:SmartReframePlan) async throws->Int {
        let asset=AVURLAsset(url:url)
        let tracks=try await asset.loadTracks(withMediaType:.video)
        guard tracks.count==1,let track=tracks.first else{throw Failure(message:"export video track")}
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData=false
        try check(reader.canAdd(output),"export reader output");reader.add(output)
        try check(reader.startReading(),"export reader start")
        defer{if reader.status == .reading{reader.cancelReading()}}
        let expectedFrames=75 // 600 source ticks at 2x + 600 at 0.5x = 1500/20
        var count=0
        while true {
            try Task.checkCancellation()
            let hasFrame=try autoreleasepool{()->Bool in
                guard let sample=output.copyNextSampleBuffer() else{return false}
                try check(count<expectedFrames,"extra decoded output picture")
                let tick=Int64(count*20)
                let pts=CMSampleBufferGetPresentationTimeStamp(sample)
                try check(pts.isNumeric && pts.epoch==0 && CMTimeCompare(pts,CMTime(value:tick,timescale:600))==0,
                          "sequential MP4 PTS at \(count)")
                guard let buffer=CMSampleBufferGetImageBuffer(sample),
                      CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
                      CVPixelBufferGetWidth(buffer)==360,CVPixelBufferGetHeight(buffer)==640,
                      CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else {
                    throw Failure(message:"decoded BGRA frame geometry")
                }
                defer{CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
                guard let bytes=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) else {
                    throw Failure(message:"decoded BGRA base")
                }
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                try check(stride>=360*4,"decoded BGRA row stride")
                for (j,m) in try expectedMarkers(at:tick,project:project,plan:plan).enumerated() {
                    let px=Int(m.0*360),py=Int(m.1*640),color=markerColors[j]
                    var found=false
                    for dy in [-8,0,8] {for dx in [-8,0,8] {
                        let x=px+dx,y=py+dy
                        guard x>=0,x<360,y>=0,y<640 else{continue}
                        let offset=y*stride+x*4
                        if abs(Int(bytes[offset+2])-color[0])<55 &&
                            abs(Int(bytes[offset+1])-color[1])<55 &&
                            abs(Int(bytes[offset])-color[2])<55 {found=true}
                    }}
                    try check(found,"sequential MP4 lost marker \(j) at \(tick)")
                }
                return true
            }
            if !hasFrame{break}
            count+=1
        }
        try check(reader.status == .completed && count==expectedFrames,"complete 75-frame export required")
        return count
    }

    /// Separate small native orientation/identity fixture, never a face recall
    /// claim. Four asymmetric gray quadrants independently reveal a flipped
    /// raster or incorrect preferred-transform application.
    private static func checkOrientation(_ folder:URL,name:String,transform:CGAffineTransform,
                                         displayWidth:Int,displayHeight:Int,orientation:String,expected:[Int]) async throws->[String:Any] {
        let url=folder.appendingPathComponent(name+".mp4")
        try await writeMovie(url,transform:transform,frameCount:12,quadrants:true)
        let asset=try await MediaPipeline.importFile(url)
        defer{try? MediaPipeline.discardUncommittedImport(asset)}
        let original=try MediaPipeline.mediaURL(for:asset),digest=try hash(original),epoch=UUID()
        let clip=Clip(assetID:asset.id,sourceDurationTicks:asset.durationTicks)
        let scan=try await SmartReframeScan.scan(asset:asset,clip:clip,requestEpoch:epoch)
        try check(scan.plan.source.width==displayWidth && scan.plan.source.height==displayHeight &&
                  scan.plan.source.orientation==orientation,"scan display orientation "+name)
        try check(scan.observationCount>0,"native orientation observation missing "+name)
        let generator=AVAssetImageGenerator(asset:AVURLAsset(url:original))
        generator.appliesPreferredTrackTransform=true;generator.maximumSize=CGSize(width:512,height:512)
        generator.requestedTimeToleranceBefore = .zero;generator.requestedTimeToleranceAfter = .zero
        let frame=try await generator.image(at:.zero)
        try check(CMTimeCompare(frame.actualTime,.zero)==0,"orientation fixture PTS "+name)
        try check(abs(Double(frame.image.width)/Double(frame.image.height)-Double(displayWidth)/Double(displayHeight))<0.01,
                  "orientation fixture image aspect "+name)
        let grid=try SmartReframeScan.raster(frame.image)
        try check(grid.count==256,"orientation fixture raster size")
        let positions=[2*16+2,2*16+13,13*16+2,13*16+13]
        let actual=positions.map{Int(grid[$0])}
        try check(zip(actual,expected).allSatisfy{abs($0.0-$0.1)<25},"wrong raster quadrant order "+name+" "+String(describing:actual))
        try check(try SmartReframeScan.sourceIsCurrent(scan,asset:asset,requestEpoch:epoch),"orientation source identity")
        let reopened=try SmartReframePlan.decodeBounded(scan.plan.encodeBounded())
        try check(try await SmartReframeScan.revalidateRestored(reopened,asset:asset),"restored review source rejected")
        let descriptor=reopened.source
        let wrong=SmartReframeSource(assetID:descriptor.assetID,fileIdentity:descriptor.fileIdentity,
            orientation:descriptor.orientation,width:descriptor.width+1,height:descriptor.height,
            startTick:descriptor.startTick,durationTicks:descriptor.durationTicks,evidenceEngine:descriptor.evidenceEngine)
        guard let mismatched=SmartReframePlan.make(source:wrong,observations:[]) else{throw Failure(message:"mismatched geometry control")}
        try check(try await !SmartReframeScan.revalidateRestored(mismatched,asset:asset),"restored wrong geometry accepted")
        try check(try !SmartReframeScan.sourceIsCurrent(scan,asset:asset,requestEpoch:UUID()),"wrong epoch accepted")
        let cancelled=Task { @MainActor in
            try await SmartReframeScan.scan(asset:asset,clip:clip,requestEpoch:UUID())
        }
        cancelled.cancel()
        do { _=try await cancelled.value;throw Failure(message:"cancelled scan published a result") }
        catch is CancellationError {}
        // Only this disposable fixture's private staged metadata is changed;
        // the media bytes and the source of the main graph fixture are intact.
        try FileManager.default.setAttributes([.modificationDate:Date(timeIntervalSinceNow:120)],ofItemAtPath:original.path)
        try check(try !SmartReframeScan.sourceIsCurrent(scan,asset:asset,requestEpoch:epoch),"stale source accepted")
        try check(try await !SmartReframeScan.revalidateRestored(reopened,asset:asset),"restored stale metadata accepted")
        try check(try hash(original)==digest,"orientation source bytes changed")
        return ["name":name,"width":displayWidth,"height":displayHeight,"orientation":orientation,
                "raster_actual":actual,"raster_expected":expected,"actual_observations":scan.observationCount,
                "wrong_epoch_refused":true,"cancelled_before_scan":true,"stale_metadata_refused":true,"original_bytes_unchanged":true,
                "restored_identity_verified":true,"restored_mismatched_geometry_refused":true,"restored_stale_metadata_refused":true]
    }

    static func run() async ->[String:Any] {
        var receipt:[String:Any]=["ok":false,"scope":"Separate synthetic native qualification, not physical-device or Vision face recall proof."]
        do {
            let fm=FileManager.default
            let folder=fm.temporaryDirectory.appendingPathComponent("smart-reframe-"+UUID().uuidString,isDirectory:true)
            try fm.createDirectory(at:folder,withIntermediateDirectories:false);defer{try? fm.removeItem(at:folder)}
            let source=folder.appendingPathComponent("moving-markers.mp4")
            try await writeMovie(source)
            let asset=try await MediaPipeline.importFile(source);defer{try? MediaPipeline.discardUncommittedImport(asset)}
            let original=try MediaPipeline.mediaURL(for:asset),digest=try hash(original)
            try check(asset.kind == .video && asset.durationTicks==1200,"fixture source clock")
            var clip=Clip(assetID:asset.id,sourceDurationTicks:asset.durationTicks)
            let epoch=UUID(),beforeMemory=highWater()
            let scan=try await SmartReframeScan.scan(asset:asset,clip:clip,requestEpoch:epoch)
            receipt["scan"]=["requested":scan.requestedCount,"observed":scan.observationCount,"unavailable":scan.unavailableCount,
                             "elapsed_seconds":scan.elapsedSeconds,"largest_thumbnail_rgba_bytes":scan.largestThumbnailRGBABytes,
                             "process_lifetime_high_water_before":beforeMemory,"process_lifetime_high_water_after":highWater(),
                             "detector_reaction_suggested":scan.plan.reaction != nil]
            try check(scan.observationCount>0,"no actual decoded native samples")
            // The authored source has a real picture at zero. Verify the
            // actual rational timestamp (not the scheduled request tick).
            if let first=scan.plan.observations.first {
                receipt["first_actual_pts"]=["value":first.pts.value,"timescale":Int64(first.pts.timescale)]
            }
            try check(scan.plan.observations.first?.pts.value==0,"authored zero-PTS frame was not sampled")
            if let last=scan.plan.observations.last {
                receipt["last_actual_pts"]=["value":last.pts.value,"timescale":Int64(last.pts.timescale)]
            }
            try check(scan.plan.observations.last?.pts.tick==1180,"authored terminal frame was not sampled")
            try check(scan.plan.reaction==nil,"colored markers alone do not prove a reaction inset")
            try check(try SmartReframeScan.sourceIsCurrent(scan,asset:asset,requestEpoch:epoch),"source identity changed")
            // Independent gold truth from the authored moving target, not a
            // claim that Vision recognized this synthetic rectangle.
            let rows=[0,15,30,45,59].map{frame->SmartReframeObservation in
                let t=frame*20,x=center(frame)
                let region=UnitRegion(x:x-0.065,y:0.36,width:0.13,height:0.28)!
                return .init(pts:.init(value:Int64(t),timescale:600),candidates:[.init(region:region,kind:.saliency,confidence:1)])
            }
            let observed=scan.plan.source
            let gold=SmartReframeSource(assetID:observed.assetID,fileIdentity:observed.fileIdentity,
                orientation:observed.orientation,width:observed.width,height:observed.height,
                startTick:observed.startTick,durationTicks:observed.durationTicks,evidenceEngine:"fixture-authored-gold-v1")
            guard let plan=SmartReframePlan.make(source:gold,observations:rows),
                  let canvas=EditingSize(width:360,height:640) else {throw Failure(message:"gold plan")}
            guard let fast=VelocityPiece(sourceTicks:600,timelineTicks:300),
                  let slow=VelocityPiece(sourceTicks:600,timelineTicks:1200),
                  let velocity=VelocityPlan(pieces:[fast,slow]) else{throw Failure(message:"fixture velocity")}
            clip.velocityPlan=velocity
            guard case .editable(let layout,let motion)=plan.graphProposal(clip:clip,canvas:canvas,currentSource:gold,expectedRevision:plan.revision),
                  motion != nil else{throw Failure(message:"bounded moving fixture must produce a graph-representable camera path")}
            clip.visualLayout=layout;clip.motion=motion
            var project=Project(assets:[asset],clips:[clip],canvasWidth:360,canvasHeight:640)
            try project.validate()
            try project.split(clipID:clip.id,atTimelineTick:300)
            let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
            try check(reopened==project,"graph reopen")
            let prepared=try await MediaPipeline.prepare(reopened),out=folder.appendingPathComponent("smart-reframe.mp4")
            try await MediaPipeline.export(prepared,to:out)
            let item=prepared.makePlayerItem()
            let preview=AVAssetImageGenerator(asset:item.asset);preview.videoComposition=item.videoComposition
            let exported=AVAssetImageGenerator(asset:AVURLAsset(url:out))
            var checks=0
            for gen in [preview,exported] {
                gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
                for tick in [Int64(0),100,300,600,1200] {
                    let time=CMTime(value:tick,timescale:600)
                    let frame=try await gen.image(at:time)
                    try check(CMTimeCompare(frame.actualTime,time)==0,"native preview/export PTS")
                    try check(frame.image.width==360 && frame.image.height==640,"native portrait canvas")
                    for (j,m) in try expectedMarkers(at:tick,project:reopened,plan:plan).enumerated() {
                        try check(try markerPresent(frame.image,x:m.0,y:m.1,color:markerColors[j]),"lost gold marker \(j) at \(tick)")
                        checks+=1
                    }
                }
            }
            let sequentialFrames=try await checkCompleteExport(out,project:reopened,plan:plan)
            try check(try hash(original)==digest,"original changed")
            receipt["graph"]=["decoded_marker_checks":checks,"sequential_export_frames":sequentialFrames,
                              "sequential_export_marker_checks":sequentialFrames*4,"velocity_split_reopen":true,"original_unchanged":true,
                              "gold_observations_injected":true,"native_render_with_existing_graph":true]
            let rotated=try await checkOrientation(folder,name:"rotate-90",transform:CGAffineTransform(a:0,b:1,c:-1,d:0,tx:CGFloat(height),ty:0),
                displayWidth:height,displayHeight:width,orientation:"0,1,-1,0",expected:[160,32,230,90])
            receipt["rotated_source"]=rotated
            let mirrored=try await checkOrientation(folder,name:"horizontal-mirror",transform:CGAffineTransform(a:-1,b:0,c:0,d:1,tx:CGFloat(width),ty:0),
                displayWidth:width,displayHeight:height,orientation:"-1,0,0,1",expected:[90,32,230,160])
            receipt["mirrored_source"]=mirrored
            receipt["ok"]=true
        } catch {receipt["error"]=error.localizedDescription}
        return receipt
    }
}
