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
    private static func writeMovie(_ url:URL) async throws {
        let writer=try AVAssetWriter(outputURL:url,fileType:.mp4)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,
            AVVideoWidthKey:width,AVVideoHeightKey:height,AVVideoCompressionPropertiesKey:[AVVideoAverageBitRateKey:1_500_000]])
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
        try check(writer.canAdd(input),"fixture writer input");writer.add(input)
        try check(writer.startWriting(),"fixture writer start");writer.startSession(atSourceTime:.zero)
        var finished=false;defer{if !finished && writer.status == .writing{writer.cancelWriting()}}
        guard let pool=adaptor.pixelBufferPool else{throw Failure(message:"fixture buffer pool")}
        for i in 0..<frames {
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
                for y in 0..<height {for x in 0..<width{let o=y*stride+x*4;p[o]=36;p[o+1]=36;p[o+2]=36;p[o+3]=255}}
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
        writer.endSession(atSourceTime:CMTime(value:Int64(frames),timescale:30))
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
            try check(scan.plan.reaction==nil,"colored markers alone do not prove a reaction inset")
            try check(try SmartReframeScan.sourceIsCurrent(scan,asset:asset,requestEpoch:epoch),"source identity changed")
            // Independent gold truth from the authored moving target, not a
            // claim that Vision recognized this synthetic rectangle.
            let rows=(0..<4).map{i->SmartReframeObservation in
                let t=i*300,frame=i*15,x=center(frame)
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
                    guard let c=reopened.clips.first(where:{$0.timeMap.map{tick >= $0.timelineStart && tick < $0.timelineEnd} ?? false}),
                          let st=c.timeMap?.sourceSample(atTimelineTick:tick),
                          let viewport=plan.decision(clip:c,timelineTick:tick,currentSource:plan.source)?.crop else{throw Failure(message:"source sample missing")}
                    let index=min(frames-1,Int(st/20))
                    for (j,m) in markers(index).enumerated() {
                        let x=(m.0-viewport.x)/viewport.width,y=(m.1-viewport.y)/viewport.height
                        try check(try markerPresent(frame.image,x:x,y:y,color:markerColors[j]),"lost gold marker \(j) at \(tick)")
                        checks+=1
                    }
                }
            }
            try check(try hash(original)==digest,"original changed")
            receipt["graph"]=["decoded_marker_checks":checks,"velocity_split_reopen":true,"original_unchanged":true,
                              "gold_observations_injected":true,"native_render_with_existing_graph":true]
            receipt["ok"]=true
        } catch {receipt["error"]=error.localizedDescription}
        return receipt
    }
}
