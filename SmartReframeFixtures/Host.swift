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
    private static let zonePrimary=UnitRegion(x:0.10,y:0.20,width:0.48,height:0.75)!
    private static let zoneSecondary=UnitRegion(x:0.70,y:0.05,width:0.24,height:0.30)!
    private static let zoneCenters=[(0.82,0.20),(0.34,0.575)]
    private static func zoneColors(_ frame:Int)->[[Int]] {
        frame<30 ? [markerColors[0],markerColors[1]]:[markerColors[2],markerColors[3]]
    }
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
    private static func writeMovie(_ url:URL,transform:CGAffineTransform = .identity,frameCount:Int=60,quadrants:Bool=false,zones:Bool=false) async throws {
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
                    let nx=Double(x)/Double(width),ny=Double(y)/Double(height)
                    let gray:UInt8
                    if zones {
                        // Overscan the authored gray region by two percent so
                        // source resampling cannot blur the output cell seam.
                        gray=nx>=zoneSecondary.x-0.02 && nx<zoneSecondary.x+zoneSecondary.width+0.02 &&
                            ny>=zoneSecondary.y-0.02 && ny<zoneSecondary.y+zoneSecondary.height+0.02 ? 190:40
                    } else {gray=quadrants ? (y<height/2 ? (x<width/2 ? 32:90):(x<width/2 ? 160:230)):36}
                    p[o]=gray;p[o+1]=gray;p[o+2]=gray;p[o+3]=255
                }}
                let points=zones ? zoneCenters:markers(i),colors=zones ? zoneColors(i):markerColors
                let radius=zones ? 13:8
                for (j,m) in points.enumerated() {
                    let cx=Int(m.0*Double(width)),cy=Int(m.1*Double(height)),c=colors[j]
                    for y in (cy-radius)...(cy+radius){for x in (cx-radius)...(cx+radius){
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
    private static func checkCompleteExport(_ url:URL,project:Project,plan:SmartReframePlan?) async throws->[String:Any] {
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
        let assetDuration=try await asset.load(.duration)
        let trackRange=try await track.load(.timeRange)
        var count=0,markerChecks=0,markerFailures=0
        var failureWitnesses:[[String:Any]]=[],tailWitnesses:[[String:Any]]=[]
        var lastPTS:CMTime?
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
                func matches(_ x:Int,_ y:Int,_ color:[Int])->Bool {
                    let offset=y*stride+x*4
                    return abs(Int(bytes[offset+2])-color[0])<55 &&
                        abs(Int(bytes[offset+1])-color[1])<55 && abs(Int(bytes[offset])-color[2])<55
                }
                // Preserve spatial/color evidence on the last two pictures,
                // or on the first few failures. Never retain full frame data.
                func locate(_ rgb:[Int])->[String:Any] {
                    var n=0,sx=0,sy=0,minX=360,minY=640,maxX = -1,maxY = -1
                    for y in 0..<640 { for x in 0..<360 where matches(x,y,rgb) {
                        n+=1;sx+=x;sy+=y;minX=min(minX,x);minY=min(minY,y);maxX=max(maxX,x);maxY=max(maxY,y)
                    }}
                    return ["matching_pixels":n,"bounds":[minX,minY,maxX,maxY],
                            "centroid":n>0 ? [Double(sx)/Double(n),Double(sy)/Double(n)] : []]
                }
                var expectedPixels:[[Int]]=[],present:[Bool]=[]
                if let plan { for (j,m) in try expectedMarkers(at:tick,project:project,plan:plan).enumerated() {
                    let px=Int(m.0*360),py=Int(m.1*640),color=markerColors[j]
                    var found=false
                    for dy in [-8,0,8] {for dx in [-8,0,8] {
                        let x=px+dx,y=py+dy
                        guard x>=0,x<360,y>=0,y<640 else{continue}
                        if matches(x,y,color){found=true}
                    }}
                    expectedPixels.append([px,py]);present.append(found)
                    markerChecks+=1
                    if !found {
                        markerFailures+=1
                        if failureWitnesses.count<8 {
                            var actual:[Int]=[]
                            if px>=0,px<360,py>=0,py<640 {
                                let offset=py*stride+px*4
                                actual=[Int(bytes[offset+2]),Int(bytes[offset+1]),Int(bytes[offset])]
                            }
                            failureWitnesses.append(["tick":tick,"marker":j,"expected_pixel":[px,py],
                                "expected_rgb":color,"actual_rgb":actual,"location":locate(color)])
                        }
                    }
                }}
                if count>=expectedFrames-2 {
                    tailWitnesses.append(["tick":tick,"expected_pixels":expectedPixels,"present":present,
                                          "marker_locations":markerColors.map{locate($0)}])
                }
                lastPTS=pts
                return true
            }
            if !hasFrame{break}
            count+=1
        }
        let gridComplete=reader.status == .completed && count==expectedFrames
        return ["complete":gridComplete && markerFailures==0,"grid_complete":gridComplete,
                "marker_checks":markerChecks,"marker_failures":markerFailures,
                "marker_failure_witnesses":failureWitnesses,"tail_markers":tailWitnesses,
                "frames":count,"expected_frames":expectedFrames,"reader_status":reader.status.rawValue,
                "reader_error":reader.error?.localizedDescription ?? "",
                "last_pts_value":lastPTS?.value ?? -1,"last_pts_timescale":lastPTS?.timescale ?? 0,
                "container_duration_seconds":assetDuration.seconds.isFinite ? assetDuration.seconds : -1,
                "video_start_seconds":trackRange.start.seconds.isFinite ? trackRange.start.seconds : -1,
                "video_duration_seconds":trackRange.duration.seconds.isFinite ? trackRange.duration.seconds : -1]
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

    /// Nonmusical diagnostic pulse at 0.60...0.80 seconds. Both source
    /// pictures and the audio are authored here, never supplied by Vision.
    private static func addDiagnosticPulse(picture:URL,output:URL,folder:URL) async throws {
        let wav=folder.appendingPathComponent("multizone-diagnostic.wav")
        guard let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:1,interleaved:false),
              let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:96000),let samples=buffer.floatChannelData else {
            throw Failure(message:"diagnostic PCM allocation")
        }
        buffer.frameLength=96000
        for i in 0..<96000 {
            samples[0][i]=(28800..<38400).contains(i) ? ((i/120).isMultiple(of:2) ? 0.12:-0.12):0
        }
        do {let file=try AVAudioFile(forWriting:wav,settings:format.settings);try file.write(from:buffer)}
        defer{try? FileManager.default.removeItem(at:wav)}
        let video=AVURLAsset(url:picture),sound=AVURLAsset(url:wav),composition=AVMutableComposition()
        guard let v=try await video.loadTracks(withMediaType:.video).first,
              let a=try await sound.loadTracks(withMediaType:.audio).first,
              let pv=composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid),
              let pa=composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else {
            throw Failure(message:"diagnostic A/V source tracks")
        }
        let range=CMTimeRange(start:.zero,duration:CMTime(value:2,timescale:1))
        try pv.insertTimeRange(range,of:v,at:.zero);try pa.insertTimeRange(range,of:a,at:.zero)
        guard let session=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality),
              session.supportedFileTypes.contains(.mp4) else{throw Failure(message:"diagnostic A/V source export")}
        try await session.export(to:output,as:.mp4)
    }

    private struct PulseWitness {
        let firstBin,lastBin,channels:Int
        let rms:Double
        var json:[String:Any]{["first_bin":firstBin,"last_bin":lastBin,"channels":channels,"rms":rms,"event_count":1,"bin_seconds":0.02]}
    }
    /// Stream real decoded Float32 PCM into bounded 20-ms RMS bins. A
    /// single track count alone would miss duplicated and summed audio.
    private static func pulseWitness(_ url:URL) async throws->PulseWitness {
        let asset=AVURLAsset(url:url)
        let tracks=try await asset.loadTracks(withMediaType:.audio)
        guard tracks.count==1,let track=tracks.first else{throw Failure(message:"expected one audio track")}
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey:32,AVLinearPCMIsFloatKey:true,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false])
        try check(reader.canAdd(output),"PCM reader output");reader.add(output)
        try check(reader.startReading(),"PCM reader start")
        defer{if reader.status == .reading{reader.cancelReading()}}
        var energies=[Double](repeating:0,count:100),counts=[Int](repeating:0,count:100)
        var channels=0,total=0
        while let sample=output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let desc=CMSampleBufferGetFormatDescription(sample),
                  let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(desc),
                  (1...2).contains(asbd.pointee.mChannelsPerFrame),asbd.pointee.mBitsPerChannel==32,
                  asbd.pointee.mBytesPerFrame==4*asbd.pointee.mChannelsPerFrame,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  let block=CMSampleBufferGetDataBuffer(sample) else {throw Failure(message:"diagnostic PCM format")}
            let n=CMSampleBufferGetNumSamples(sample),pts=CMSampleBufferGetPresentationTimeStamp(sample).seconds
            let rate=asbd.pointee.mSampleRate,c=Int(asbd.pointee.mChannelsPerFrame)
            guard n>0,n<=48000,total<=400000-n,pts.isFinite,rate.isFinite,rate>=8000,rate<=192000,
                  channels==0 || channels==c,CMBlockBufferGetDataLength(block)>=n*c*4 else {
                throw Failure(message:"diagnostic PCM limits or shape change")
            }
            channels=c;total+=n
            var values=[Float](repeating:0,count:n*c)
            let copied=values.withUnsafeMutableBytes{raw->OSStatus in
                guard let base=raw.baseAddress else{return -1}
                return CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n*c*4,destination:base)
            }
            try check(copied==0,"diagnostic PCM copy")
            for i in 0..<n {
                let t=pts+Double(i)/rate
                guard t>=0,t<2 else{continue}
                let bin=min(99,Int(t/0.02))
                for channel in 0..<c {
                    let v=Double(values[i*c+channel])
                    guard v.isFinite else{throw Failure(message:"nonfinite diagnostic PCM")}
                    energies[bin]+=v*v;counts[bin]+=1
                }
            }
        }
        // Codec edit lists may trim the outermost AAC padding. The entire
        // interior 1.92 s must be present, including all pulse/silence bins.
        try check(reader.status == .completed && counts[2...97].allSatisfy{$0>=80},"incomplete diagnostic PCM interior")
        let rms=zip(energies,counts).map{$0.1>0 ? sqrt($0.0/Double($0.1)):0}
        let active=rms.indices.filter{rms[$0]>0.025}
        guard let first=active.first,let last=active.last,active.count==last-first+1,
              (27...32).contains(first),(37...42).contains(last),(7...15).contains(active.count) else {
            throw Failure(message:"diagnostic pulse event/timing mismatch "+String(describing:active))
        }
        let inner=32...37
        let level=sqrt(inner.map{energies[$0]}.reduce(0,+)/Double(inner.map{counts[$0]}.reduce(0,+)))
        try check(level>0.05 && level<0.25,"diagnostic pulse level")
        return .init(firstBin:first,lastBin:last,channels:channels,rms:level)
    }

    /// Check both actual cells at every frame, including the exact seam.
    private static func checkMultiZonePictures(_ outputURL:URL) async throws->Int {
        let asset=AVURLAsset(url:outputURL)
        guard let track=try await asset.loadTracks(withMediaType:.video).first else{throw Failure(message:"MultiZone video")}
        let reader=try AVAssetReader(asset:asset)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
        try check(reader.canAdd(output),"MultiZone picture reader");reader.add(output)
        try check(reader.startReading(),"MultiZone picture reader start")
        defer{if reader.status == .reading{reader.cancelReading()}}
        var frame=0
        while let sample=output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts=CMSampleBufferGetPresentationTimeStamp(sample)
            try check(frame<60 && pts.isNumeric && pts.epoch==0 && CMTimeCompare(pts,CMTime(value:Int64(frame),timescale:30))==0,"MultiZone picture PTS")
            guard let pixels=CMSampleBufferGetImageBuffer(sample),CVPixelBufferGetWidth(pixels)==360,
                  CVPixelBufferGetHeight(pixels)==640,CVPixelBufferGetPixelFormatType(pixels)==kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(pixels,.readOnly)==kCVReturnSuccess else{throw Failure(message:"MultiZone picture shape")}
            defer{CVPixelBufferUnlockBaseAddress(pixels,.readOnly)}
            let stride=CVPixelBufferGetBytesPerRow(pixels)
            guard stride>=360*4,let bytes=CVPixelBufferGetBaseAddress(pixels)?.assumingMemoryBound(to:UInt8.self) else{throw Failure(message:"MultiZone picture pixels")}
            func matches(_ x:Int,_ y:Int,_ rgb:[Int],_ tolerance:Int)->Bool {
                let off=y*stride+x*4
                return abs(Int(bytes[off+2])-rgb[0])<tolerance && abs(Int(bytes[off+1])-rgb[1])<tolerance && abs(Int(bytes[off])-rgb[2])<tolerance
            }
            let colors=zoneColors(frame)
            try check(matches(180,128,colors[0],55) && matches(180,448,colors[1],55),"MultiZone cell/source identity at \(frame)")
            try check(matches(20,255,[190,190,190],45) && matches(20,256,[40,40,40],45),"MultiZone exact seam y=256 at \(frame)")
            frame+=1
        }
        try check(reader.status == .completed && frame==60,"MultiZone full 60-frame decode")
        return frame
    }

    private static func checkStaticMultiZone(_ folder:URL) async throws->[String:Any] {
        let picture=folder.appendingPathComponent("multizone-picture.mp4"),source=folder.appendingPathComponent("multizone-source.mp4")
        try await writeMovie(picture,zones:true)
        try await addDiagnosticPulse(picture:picture,output:source,folder:folder)
        let asset=try await MediaPipeline.importFile(source)
        defer{try? MediaPipeline.discardUncommittedImport(asset)}
        let original=try MediaPipeline.mediaURL(for:asset),digest=try hash(original)
        try check(asset.durationTicks==1200,"MultiZone fixture clock")
        let clip=Clip(assetID:asset.id,sourceDurationTicks:1200),canvas=EditingSize(width:360,height:640)!
        let control=Project(assets:[asset],clips:[clip],canvasWidth:360,canvasHeight:640)
        // Authored manual ROI confirmation, not fabricated Vision evidence.
        let descriptor=SmartReframeSource(assetID:asset.id,fileIdentity:"fixture-authored-multizone",orientation:"1,0,0,1",
            width:640,height:360,startTick:0,durationTicks:1200,evidenceEngine:"fixture-authored-manual-multizone")
        guard let plan=SmartReframePlan.make(source:descriptor,observations:[]),
              let stack=plan.applyingConfirmedReaction(to:control,reviewedClip:clip,reviewedAsset:asset,
                reviewedCanvas:canvas,currentSource:descriptor,expectedRevision:plan.revision,primary:zonePrimary,secondary:zoneSecondary,
                protectedPrimary:UnitRegion(x:0.30,y:0.53,width:0.08,height:0.09)!,
                protectedSecondary:UnitRegion(x:0.78,y:0.15,width:0.08,height:0.10)!,
                cameraFraction:0.40,allowUnobservedManualRange:true) else{throw Failure(message:"manual MultiZone graph")}
        try check(plan.reaction==nil && stack.clips[0].visualLayout?.webcam==zoneSecondary,"manual MultiZone confirmation")
        var history=try ProjectHistory(control);try history.edit{$0=stack}
        history.undo();try check(history.current==control,"MultiZone Undo")
        history.redo();try check(history.current==stack,"MultiZone Redo")
        let stacked=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(history.current))
        try check(stacked==stack,"MultiZone reopen")
        let baselineURL=folder.appendingPathComponent("multizone-control.mp4"),stackURL=folder.appendingPathComponent("multizone-stack.mp4")
        let baseline=try await MediaPipeline.prepare(control)
        try await MediaPipeline.export(baseline,to:baselineURL)
        let prepared=try await MediaPipeline.prepare(stacked)
        try await MediaPipeline.export(prepared,to:stackURL)
        let frameCount=try await checkMultiZonePictures(stackURL)
        let authored=try await pulseWitness(original),base=try await pulseWitness(baselineURL),actual=try await pulseWitness(stackURL)
        let baseRatio=base.rms/authored.rms,stackRatio=actual.rms/base.rms
        try check((0.85...1.15).contains(baseRatio) && (0.90...1.10).contains(stackRatio) &&
                  actual.channels==base.channels && abs(actual.firstBin-base.firstBin)<=1 && abs(actual.lastBin-base.lastBin)<=1 &&
                  abs(base.firstBin-authored.firstBin)<=1 && abs(base.lastBin-authored.lastBin)<=1,"MultiZone audio time/gain changed")
        try check(try hash(original)==digest,"MultiZone original changed")
        return ["manual_confirmation":true,"vision_recall_claimed":false,"frames":frameCount,"cell_marker_checks":frameCount*2,
                "seam_y":256,"seam_checks":frameCount*2,"source_pcm":authored.json,"control_pcm":base.json,"stack_pcm":actual.json,
                "control_to_source_rms":baseRatio,"stack_to_control_rms":stackRatio,"undo_redo_reopen":true,"original_unchanged":true]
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
            receipt["preview_export_interior_checks"]=checks
            let witness=try await checkCompleteExport(out,project:reopened,plan:plan)
            receipt["motion_export_witness"]=witness
            var failures:[String]=[]
            // Compare exact terminal ticks of the original composed graph
            // against the final MP4 seek, independently of sequential BGRA.
            // A missing marker is still a failure, even with all 75 PTS.
            var tailSeeks:[[String:Any]]=[]
            for name in ["original_graph","fresh_original_graph","exported_mp4"] {
                for tick in [Int64(1460),1480] {
                    let gen:AVAssetImageGenerator
                    if name=="fresh_original_graph" {
                        gen=AVAssetImageGenerator(asset:item.asset);gen.videoComposition=item.videoComposition
                        gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
                    } else {gen=name=="original_graph" ? preview:exported}
                    do {
                        let requested=CMTime(value:tick,timescale:600)
                        let frame=try await gen.image(at:requested)
                        let exact=CMTimeCompare(frame.actualTime,requested)==0
                        let expected=try expectedMarkers(at:tick,project:reopened,plan:plan)
                        let found=try expected.enumerated().map { j,m in
                            try markerPresent(frame.image,x:m.0,y:m.1,color:markerColors[j])
                        }
                        let valid=exact && frame.image.width==360 && frame.image.height==640 && found.allSatisfy{$0}
                        tailSeeks.append(["lane":name,"tick":tick,"exact":exact,"actual_pts_value":frame.actualTime.value,
                            "actual_pts_timescale":frame.actualTime.timescale,"dimensions":[frame.image.width,frame.image.height],
                            "expected_pixels":expected.map{[Int($0.0*360),Int($0.1*640)]},"marker_present":found])
                        if !valid {failures.append("Terminal seek \(name) at \(tick) failed geometry, PTS or marker check")}
                    } catch is CancellationError {throw CancellationError()}
                    catch {
                        tailSeeks.append(["lane":name,"tick":tick,"error":error.localizedDescription])
                        failures.append("Terminal seek \(name) at \(tick) failed: \(error.localizedDescription)")
                    }
                }
            }
            receipt["terminal_seek_witnesses"]=tailSeeks
            if witness["complete"] as? Bool != true {
                failures.append("Motion: 75 exact frames and all markers required; frames \(witness["frames"] ?? "unknown"), marker failures \(witness["marker_failures"] ?? "unknown")")
            }
            if !failures.isEmpty {
                // Verify authored terminal source independently of graph/export.
                do {
                    let gen=AVAssetImageGenerator(asset:AVURLAsset(url:original))
                    gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
                    let requested=CMTime(value:1180,timescale:600)
                    let frame=try await gen.image(at:requested)
                    let found=try markers(59).enumerated().map { j,m in
                        try markerPresent(frame.image,x:m.0,y:m.1,color:markerColors[j])
                    }
                    receipt["authored_terminal_source"]=["exact":CMTimeCompare(frame.actualTime,requested)==0,
                        "actual_pts_value":frame.actualTime.value,"actual_pts_timescale":frame.actualTime.timescale,
                        "marker_present":found,"dimensions":[frame.image.width,frame.image.height]]
                } catch is CancellationError {throw CancellationError()}
                catch {receipt["authored_terminal_source_error"]=error.localizedDescription}
                // Same timing and split, no reframe layout or CameraCurve.
                // A failed control distinguishes a shared export limitation
                // from the new planner without weakening the motion gate.
                do {
                    var control=reopened
                    for i in control.clips.indices {control.clips[i].visualLayout=nil;control.clips[i].motion=nil}
                    try control.validate()
                    let controlURL=folder.appendingPathComponent("velocity-control.mp4")
                    let controlMedia=try await MediaPipeline.prepare(control)
                    try await MediaPipeline.export(controlMedia,to:controlURL)
                    receipt["velocity_control_witness"]=try await checkCompleteExport(controlURL,project:control,plan:nil)
                } catch is CancellationError {throw CancellationError()}
                catch {receipt["velocity_control_error"]=error.localizedDescription}
            }
            let sequentialFrames=witness["frames"] as? Int ?? 0
            try check(try hash(original)==digest,"original changed")
            receipt["graph"]=["decoded_marker_checks":checks,"sequential_export_frames":sequentialFrames,
                              "sequential_export_marker_checks":witness["marker_checks"] as? Int ?? 0,
                              "sequential_export_marker_failures":witness["marker_failures"] as? Int ?? -1,"velocity_split_reopen":true,"original_unchanged":true,
                              "gold_observations_injected":true,"native_render_with_existing_graph":true]
            do {let rotated=try await checkOrientation(folder,name:"rotate-90",transform:CGAffineTransform(a:0,b:1,c:-1,d:0,tx:CGFloat(height),ty:0),
                displayWidth:height,displayHeight:width,orientation:"0,1,-1,0",expected:[160,32,230,90])
            receipt["rotated_source"]=rotated
            } catch is CancellationError {throw CancellationError()}
            catch {failures.append("Rotation: \(error.localizedDescription)")}
            do {let mirrored=try await checkOrientation(folder,name:"horizontal-mirror",transform:CGAffineTransform(a:-1,b:0,c:0,d:1,tx:CGFloat(width),ty:0),
                displayWidth:width,displayHeight:height,orientation:"-1,0,0,1",expected:[90,32,230,160])
            receipt["mirrored_source"]=mirrored
            } catch is CancellationError {throw CancellationError()}
            catch {failures.append("Mirror: \(error.localizedDescription)")}
            do {receipt["multizone"]=try await checkStaticMultiZone(folder)}
            catch is CancellationError {throw CancellationError()}
            catch {failures.append("MultiZone: \(error.localizedDescription)")}
            receipt["ok"]=failures.isEmpty
            if !failures.isEmpty {receipt["error"]=failures.joined(separator:" | ");receipt["failures"]=failures}
        } catch {receipt["error"]=error.localizedDescription}
        return receipt
    }
}
