// SPDX-License-Identifier: MIT
import SwiftUI
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import EditingCore

@main struct MediaIOFixtureApp: App {
    var body: some Scene { WindowGroup { FixtureHost() } }
}
private struct FixtureHost:View {
    @State private var started=false
    @State private var status="Starting local Media I/O fixture"
    var body: some View {
        VStack {Text(status);ScrollView {MediaIOConversionPanel(onClose:{})}}
            .padding().task {
                guard !started else{return};started=true
                let receipt=await MediaIOQualification.run()
                status=receipt["ok"] as? Bool == true ? "Media I/O passed" : "Media I/O failed"
                if let url=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask).first?.appendingPathComponent("media-io-receipt.json"),
                   let data=try? JSONSerialization.data(withJSONObject:receipt,options:[.prettyPrinted,.sortedKeys]) { try? data.write(to:url,options:.atomic) }
            }
    }
}
@MainActor private enum MediaIOQualification {
    private struct Failure:LocalizedError {let message:String;var errorDescription:String?{message}}
    private static func check(_ condition:Bool,_ message:String)throws {if !condition{throw Failure(message:message)}}
    static func run() async -> [String:Any] {
        var details:[String:Any]=[:]
        do {
            let root=try MediaIOConverter.makeWorkspace();defer{try? FileManager.default.removeItem(at:root)}
            details["copy_benchmark"] = try copyBenchmark(root)
            details["photos"] = try await photoChecks(root)
            details["video"] = try await videoChecks(root)
            details["storage_fault"] = try await storageFaultChecks(root)
            details["ok"]=true
        } catch {details["ok"]=false;details["error"]=error.localizedDescription}
        return details
    }
    private static func digest(_ url:URL)throws -> String {
        let handle=try FileHandle(forReadingFrom:url);defer{try? handle.close()};var sha=SHA256()
        while let block=try handle.read(upToCount:1024*1024),!block.isEmpty {sha.update(data:block)}
        return sha.finalize().map{String(format:"%02x",$0)}.joined()
    }
    private static func copyBenchmark(_ root:URL)throws->[String:Any] {
        let fm=FileManager.default, source=root.appendingPathComponent("test64MiB.bin")
        _=fm.createFile(atPath:source.path,contents:nil)
        let handle=try FileHandle(forWritingTo:source)
        for i in 0..<64 {try handle.write(contentsOf:Data(repeating:UInt8(i),count:1024*1024))};try handle.close()
        let hash=try digest(source)
        var double:[Double]=[],fast:[Double]=[]
        for i in 0..<3 {
            for fastPath in (i%2==0 ? [false,true] : [true,false]) {
                let stage=try MediaIOOwnedStage.create(in:root,filename:"own.bin");defer{stage.discard()}
                let final=root.appendingPathComponent(UUID().uuidString+".bin");defer{try? fm.removeItem(at:final)}
                let start=ProcessInfo.processInfo.systemUptime
                try fm.copyItem(at:source,to:stage.file)
                if fastPath{try stage.publish(to:final)}else{try fm.copyItem(at:stage.file,to:final)}
                let elapsed=(ProcessInfo.processInfo.systemUptime-start)*1000
                try check(try digest(final)==hash,"copy benchmark changed bytes")
                if fastPath{
                    let a=try fm.attributesOfItem(atPath:stage.file.path)[.systemFileNumber] as? NSNumber
                    let b=try fm.attributesOfItem(atPath:final.path)[.systemFileNumber] as? NSNumber
                    try check(a != nil && a==b,"publication did not preserve inode");fast.append(elapsed)
                }else{double.append(elapsed)}
            }
        }
        try check(try digest(source)==hash,"borrowed original changed")
        return ["bytes":64*1024*1024,"baseline_logical_copies":2,"candidate_logical_copies":1,"baseline_ms":double,"candidate_ms":fast,"scope":"local Simulator, copyItem may clone; no physical I/O or XS Max claim"]
    }
    private static func pixel(_ image:CGImage,x:Int,y:Int)throws->[UInt8] {
        var values=[UInt8](repeating:0,count:4)
        guard image.width>x,image.height>y,let crop=image.cropping(to:CGRect(x:x,y:y,width:1,height:1)) else {throw Failure(message:"invalid pixel")}
        let ok=values.withUnsafeMutableBytes{raw->Bool in
            guard let c=CGContext(data:raw.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue) else{return false}
            c.draw(crop,in:CGRect(x:0,y:0,width:1,height:1));return true
        };try check(ok,"pixel readback failed");return values
    }
    private static func image(_ url:URL)throws->CGImage {
        guard let s=CGImageSourceCreateWithURL(url as CFURL,nil),let i=CGImageSourceCreateImageAtIndex(s,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary)else{throw Failure(message:"image decode")};return i
    }
    private static func alphaControl(_ url:URL,translucent:Bool)throws {
        guard let ctx=CGContext(data:nil,width:32,height:24,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue) else{throw Failure(message:"RGBA control")}
        let rect=CGRect(x:0,y:0,width:32,height:24)
        ctx.setFillColor(red:0,green:0.6,blue:0.8,alpha:1);ctx.fill(rect)
        if translucent { let one=CGRect(x:16,y:12,width:1,height:1);ctx.clear(one);ctx.setFillColor(red:0,green:0.6,blue:0.8,alpha:0.5);ctx.fill(one) }
        guard let cg=ctx.makeImage(),let writer=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil) else{throw Failure(message:"RGBA fixture")}
        CGImageDestinationAddImage(writer,cg,nil);try check(CGImageDestinationFinalize(writer),"RGBA control write")
    }
    private static func photoChecks(_ root:URL) async throws->[String:Any] {
        // PNG under a misleading extension must be recognized by ImageIO.
        let source=root.appendingPathComponent("transparent.mov")
        guard let context=CGContext(data:nil,width:80,height:48,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)else{throw Failure(message:"photo context")}
        context.clear(CGRect(x:0,y:0,width:80,height:48));context.setFillColor(red:1,green:0,blue:0,alpha:1);context.fill(CGRect(x:0,y:0,width:40,height:48))
        guard let cg=context.makeImage(),let writer=CGImageDestinationCreateWithURL(source as CFURL,UTType.png.identifier as CFString,1,nil)else{throw Failure(message:"photo encode")}
        CGImageDestinationAddImage(writer,cg,nil);try check(CGImageDestinationFinalize(writer),"PNG fixture failed")
        let before=try digest(source), input=try await MediaIOConverter.open(source,in:root);defer{input.stage.discard()}
        try check(input.probe.kind == .image && input.probe.width==80 && input.probe.height==48,"format guessed by extension")
        let png=try await MediaIOConverter.convertPhoto(input,format:.png,alpha:.preserve,in:root)
        try check(png.pendingRetirement==nil,"unexpected PNG staging retirement failure")
        let p=try image(png.url);try check(p.width==80 && p.height==48,"PNG resolution changed")
        let transparent=try pixel(p,x:65,y:20),red=try pixel(p,x:15,y:20)
        try check(transparent[3]==0 && red[0]>200 && red[3]>240,"PNG alpha/color lost")
        var refused=false
        do {_=try await MediaIOConverter.convertPhoto(input,format:.jpeg,alpha:.preserve,in:root)}catch MediaIOIssue.alpha{refused=true}
        try check(refused,"opaque format silently discarded alpha")
        let jpg=try await MediaIOConverter.convertPhoto(input,format:.jpeg,alpha:.flattenWhite,in:root)
        try check(jpg.pendingRetirement==nil,"unexpected JPEG staging retirement failure")
        let j=try image(jpg.url),white=try pixel(j,x:65,y:20)
        try check(j.width==80 && j.height==48 && white.prefix(3).allSatisfy{$0>235},"white matte or resolution invalid")
        // An alpha plane with entirely opaque pixels need not be flattened.
        // Just one translucent pixel is enough to reject an opaque target.
        let opaque=root.appendingPathComponent("opaque-RGBA.png"),single=root.appendingPathComponent("one-translucent.png")
        try alphaControl(opaque,translucent:false);try alphaControl(single,translucent:true)
        let opaqueInput=try await MediaIOConverter.open(opaque,in:root);defer{opaqueInput.stage.discard()}
        let opaqueJPG=try await MediaIOConverter.convertPhoto(opaqueInput,format:.jpeg,alpha:.preserve,in:root)
        let oc=try image(opaqueJPG.url);try check(oc.width==32 && oc.height==24,"opaque RGBA refused or resized")
        let singleImage=try image(single)
        var translucentPixels=0
        for y in 0..<24 {for x in 0..<32 {if try pixel(singleImage,x:x,y:y)[3]<255 {translucentPixels += 1}}}
        try check(translucentPixels==1,"one-pixel alpha control invalid")
        let singleInput=try await MediaIOConverter.open(single,in:root);defer{singleInput.stage.discard()}
        var singleRefused=false
        do {_=try await MediaIOConverter.convertPhoto(singleInput,format:.jpeg,alpha:.preserve,in:root)}catch MediaIOIssue.alpha{singleRefused=true}
        try check(singleRefused,"single translucent pixel silently lost")
        var optional:[String:String]=[:]
        for format in [MediaIOImageFormat.tiff,.heic] {
            guard MediaIOConverter.imageFormats().contains(format) else {optional[format.rawValue]="not advertised";continue}
            do { let out=try await MediaIOConverter.convertPhoto(input,format:format,alpha:.flattenWhite,in:root);let i=try image(out.url);try check(i.width==80 && i.height==48,"optional format dimensions");optional[format.rawValue]="native encoded and decoded" }
            catch is CancellationError {throw CancellationError()}
            catch {optional[format.rawValue]="not qualified: \(error.localizedDescription)"}
        }
        try check(try digest(source)==before,"image original changed")
        return ["PNG_alpha":true,"JPEG_explicit_matte":true,"opaque_rgba_to_jpeg":true,"one_translucent_pixel_refused":true,"content_detection":true,"formats_reported":MediaIOConverter.imageFormats().map(\.rawValue),"optional_formats":optional,"png_ms":png.seconds*1000,"jpeg_ms":jpg.seconds*1000]
    }
    private static func storageFaultChecks(_ root:URL) async throws->[String:Any] {
        let fm=FileManager.default,workspace=root.appendingPathComponent("storage-fixture",isDirectory:true)
        try fm.createDirectory(at:workspace,withIntermediateDirectories:false)
        let a=root.appendingPathComponent("storage-A.png"),b=root.appendingPathComponent("storage-B.png")
        try alphaControl(a,translucent:false)
        // Deterministic noisy RGB PNG exceeds a 1 MiB injected ceiling; no
        // actual disk filling. A valid B is retried using the same real path.
        guard let ctx=CGContext(data:nil,width:1024,height:1024,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue),
              let data=ctx.data?.assumingMemoryBound(to:UInt8.self) else{throw Failure(message:"storage fixture allocation")}
        var random:UInt32=0x9e3779b9
        for y in 0..<1024 {for x in 0..<1024 {let offset=y*ctx.bytesPerRow+x*4;for channel in 0..<3 {random=1664525 &* random &+ 1013904223;data[offset+channel]=UInt8(truncatingIfNeeded:random>>24)};data[offset+3]=255}}
        guard let img=ctx.makeImage(),let writer=CGImageDestinationCreateWithURL(b as CFURL,UTType.png.identifier as CFString,1,nil) else{throw Failure(message:"storage fixture PNG")}
        CGImageDestinationAddImage(writer,img,nil);try check(CGImageDestinationFinalize(writer),"storage PNG write")
        let aHash=try digest(a),bHash=try digest(b),bSize=try b.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        try check(bSize>1024*1024,"injected failure must occur after first 1MiB write")
        let first=try await MediaIOConverter.open(a,in:workspace);defer{first.stage.discard()}
        let before=Set(try fm.contentsOfDirectory(atPath:workspace.path))
        var refused=false
        do {let unexpected=try await MediaIOConverter.open(b,in:workspace,writeLimit:1024*1024);unexpected.stage.discard()}
        catch MediaIOIssue.storageLimit {refused=true}
        try check(refused,"injected storage limit did not refuse B")
        try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==before,"failed B left a partial directory")
        try check(try digest(first.stage.file)==aHash,"A changed after B write failure")
        let stillUsable=try await MediaIOConverter.convertPhoto(first,format:.png,alpha:.preserve,in:workspace)
        let decoded=try image(stillUsable.url);try check(decoded.width==32 && decoded.height==24,"A no longer converts after B failure")
        try check(try stillUsable.output.release() == .removed,"release A output")
        try check(try stillUsable.output.release() == .alreadyAbsent,"missing output was not acknowledged")
        let second=try await MediaIOConverter.open(b,in:workspace);defer{second.stage.discard()}
        let firstBytes=try first.stage.verifiedBytes(),secondBytes=try second.stage.verifiedBytes()
        let peak=firstBytes+secondBytes
        try check(try digest(second.stage.file)==bHash,"retry B changed source bytes")
        try first.stage.discardChecked();try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==Set([second.stage.directory.lastPathComponent]),"A retirement or B retention failed")
        let aAfter=try digest(a),bAfter=try digest(b)
        try check(aAfter==aHash && bAfter==bHash,"borrowed originals changed")
        return ["partial_write_refusal":true,"prior_input_conversion":true,"retry_B":true,"already_absent_output":true,"observed_peak_logical_input_bytes":peak,"originals_unchanged":true,"scope":"injected 1MiB write ceiling; not physical low-disk or mounted UI proof"]
    }

    private static func movie(_ url:URL) async throws {
        let width=160,height=96,writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height])
        let adapter=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
        guard writer.canAdd(input)else{throw Failure(message:"video writer input")};writer.add(input)
        guard writer.startWriting()else{throw writer.error ?? Failure(message:"video writer start")};writer.startSession(atSourceTime:.zero)
        var done=false;defer{if !done{writer.cancelWriting()}}
        for i in 0..<30 {
            try Task.checkCancellation()
            for _ in 0..<200 where !input.isReadyForMoreMediaData {try await Task.sleep(nanoseconds:5_000_000)}
            guard input.isReadyForMoreMediaData,let pool=adapter.pixelBufferPool else{throw Failure(message:"video writer stalled")}
            var optional:CVPixelBuffer?;guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&optional)==kCVReturnSuccess,let buffer=optional else{throw Failure(message:"video buffer")}
            CVPixelBufferLockBaseAddress(buffer,[])
            if let bytes=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self){
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height {for x in 0..<width{let o=y*stride+x*4;bytes[o]=i>=20 ? 230:12;bytes[o+1]=(10..<20).contains(i) ? 230:12;bytes[o+2]=i<10 ? 230:12;bytes[o+3]=255}}
            }
            CVPixelBufferUnlockBaseAddress(buffer,[])
            try check(adapter.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:30)),"video append")
        }
        writer.endSession(atSourceTime:CMTime(value:1,timescale:1));input.markAsFinished();await writer.finishWriting();guard writer.status == .completed else{throw writer.error ?? Failure(message:"video finish")};done=true
    }
    private static func movieWithAudio(_ picture:URL,to output:URL,root:URL,reverseStereo:Bool=false) async throws {
        let wav=root.appendingPathComponent("diagnostic-"+UUID().uuidString+".wav")
        defer{try? FileManager.default.removeItem(at:wav)}
        guard let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:2,interleaved:false),
              let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48000),let samples=buffer.floatChannelData else {throw Failure(message:"diagnostic stereo PCM")}
        buffer.frameLength=48000
        for i in 0..<48000 {
            let t=Double(i)/48000
            let early:Float=(0.10..<0.35).contains(t) ? Float(0.20*sin(2*Double.pi*440*t)):0
            let late:Float=(0.60..<0.85).contains(t) ? Float(0.20*sin(2*Double.pi*660*t)):0
            samples[0][i]=reverseStereo ? late : early
            samples[1][i]=reverseStereo ? early : late
        }
        do { let file=try AVAudioFile(forWriting:wav,settings:format.settings);try file.write(from:buffer) }
        let movie=AVURLAsset(url:picture),audio=AVURLAsset(url:wav),composition=AVMutableComposition()
        guard let v=try await movie.loadTracks(withMediaType:.video).first,let a=try await audio.loadTracks(withMediaType:.audio).first,
              let pv=composition.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid),
              let pa=composition.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw Failure(message:"diagnostic composition")}
        let range=CMTimeRange(start:.zero,duration:CMTime(value:1,timescale:1))
        try pv.insertTimeRange(range,of:v,at:.zero);try pa.insertTimeRange(range,of:a,at:.zero)
        guard let session=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetHighestQuality),session.supportedFileTypes.contains(.mp4) else {throw Failure(message:"diagnostic audio export")}
        try await session.export(to:output,as:.mp4)
    }
    /// Independent native readback: stereo channel identity, not merely a
    /// nonempty audio sample. Staggered diagnostic pulses are not music.
    private static func stereoWitness(_ url:URL) async throws->[Double] {
        let video=AVURLAsset(url:url)
        let tracks=try await video.loadTracks(withMediaType:.audio)
        guard let track=tracks.first,tracks.count==1 else{throw Failure(message:"stereo track lost")}
        let result=try await stereoLevels(asset:video,track:track)
        try check(result[0]>0.05 && result[1]<0.025 && result[2]<0.025 && result[3]>0.05,"stereo identity/timing lost: \(result)")
        return result
    }
    private static func stereoLevels(asset video:AVURLAsset,track:AVAssetTrack) async throws->[Double] {
        let reader=try AVAssetReader(asset:video)
        let output=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM,AVLinearPCMBitDepthKey:32,AVLinearPCMIsFloatKey:true,AVLinearPCMIsBigEndianKey:false,AVLinearPCMIsNonInterleaved:false])
        guard reader.canAdd(output)else{throw Failure(message:"stereo reader")};reader.add(output)
        guard reader.startReading()else{throw Failure(message:"stereo reader start")};defer{reader.cancelReading()}
        var energy=[Double](repeating:0,count:4),counts=[Int](repeating:0,count:2),frames=0
        while let sample=output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let desc=CMSampleBufferGetFormatDescription(sample),let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(desc),
                  asbd.pointee.mChannelsPerFrame==2,asbd.pointee.mBitsPerChannel==32,asbd.pointee.mBytesPerFrame==8,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
                  asbd.pointee.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  let block=CMSampleBufferGetDataBuffer(sample) else{throw Failure(message:"decoded channel shape changed")}
            let n=CMSampleBufferGetNumSamples(sample),pts=CMSampleBufferGetPresentationTimeStamp(sample).seconds,rate=asbd.pointee.mSampleRate
            guard n>0,n<=48000,pts.isFinite,rate.isFinite,rate>=8000,rate<=192000,frames<=400000-n,CMBlockBufferGetDataLength(block)>=n*8 else{throw Failure(message:"stereo fixture bounds")}
            frames+=n
            var floats=[Float](repeating:0,count:n*2)
            let result=floats.withUnsafeMutableBytes{raw -> OSStatus in
                guard let base=raw.baseAddress else{return -1};return CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:n*8,destination:base)
            }
            try check(result==0,"stereo sample copy")
            for i in 0..<n {
                let t=pts+Double(i)/rate
                let window=(0.16..<0.29).contains(t) ? 0 : (0.66..<0.79).contains(t) ? 1 : -1
                guard window>=0 else{continue}
                let l=Double(floats[2*i]),r=Double(floats[2*i+1]);guard l.isFinite,r.isFinite else{throw Failure(message:"nonfinite stereo samples")}
                energy[window*2]+=l*l;energy[window*2+1]+=r*r;counts[window]+=1
            }
        }
        try check(reader.status == .completed && counts.allSatisfy{$0>=800},"incomplete stereo readback")
        let rms=(0..<4).map{sqrt(energy[$0]/Double(counts[$0/2]))}
        return rms
    }
    /// Distinct audio tracks are not interchangeable with stereo channels.
    /// A native two-stream MOV is verified before the public open entry point
    /// is exercised; a failed fixture construction cannot count as refusal.
    private static func multiTrackRefusal(picture:URL,first:URL,root:URL) async throws->[String:Any] {
        let fm=FileManager.default
        let second=root.appendingPathComponent("reverse-diagnostic.mp4")
        defer{try? fm.removeItem(at:second)}
        try await movieWithAudio(picture,to:second,root:root,reverseStereo:true)
        let original=root.appendingPathComponent("two-distinct-stereo-tracks.mov")
        defer{try? fm.removeItem(at:original)}
        let a=AVURLAsset(url:first),b=AVURLAsset(url:second),composition=AVMutableComposition()
        for (asset,type) in [(a,AVMediaType.video),(a,AVMediaType.audio),(b,AVMediaType.audio)] {
            guard let track=try await asset.loadTracks(withMediaType:type).first,
                  let lane=composition.addMutableTrack(withMediaType:type,preferredTrackID:kCMPersistentTrackID_Invalid) else{throw Failure(message:"two-track fixture assembly")}
            let range=try await track.load(.timeRange)
            try lane.insertTimeRange(CMTimeRange(start:range.start,duration:CMTimeMinimum(range.duration,CMTime(value:1,timescale:1))),of:track,at:.zero)
        }
        guard let session=AVAssetExportSession(asset:composition,presetName:AVAssetExportPresetPassthrough),session.supportedFileTypes.contains(.mov) else{throw Failure(message:"two-track fixture passthrough")}
        try await session.export(to:original,as:.mov)
        let source=AVURLAsset(url:original),tracks=try await source.loadTracks(withMediaType:.audio)
        try check(tracks.count==2 && Set(tracks.map(\.trackID)).count==2,"fixture must contain two independent audio tracks")
        var patterns=Set<Int>(),witnesses:[[Double]]=[]
        for lane in tracks {
            let rms=try await stereoLevels(asset:source,track:lane)
            let active=rms.indices.filter{rms[$0]>0.05}
            try check((active==[0,3] || active==[1,2]) && rms.indices.allSatisfy{active.contains($0) || rms[$0]<0.025},"unexpected independent track pattern \(rms)")
            patterns.insert(active[0]);witnesses.append(rms)
        }
        try check(patterns==Set([0,1]),"two distinct tracks not independently decoded")
        let before=Set(try fm.contentsOfDirectory(atPath:root.path)),hash=try digest(original)
        var refused=false
        do {let unexpected=try await MediaIOConverter.open(original,in:root);unexpected.stage.discard()}
        catch MediaIOIssue.unsupported {refused=true}
        try check(refused,"multi-track input admitted for conversion")
        try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"refused multi-track input left staged/public file")
        try check(try digest(original)==hash,"multi-track source changed")
        return ["two_distinct_tracks":true,"track_RMS_witnesses":witnesses,"whole_file_conversion_refused":true,"no_result_or_stage":true,"source_unchanged":true]
    }

    private static func videoChecks(_ root:URL) async throws->[String:Any] {
        let src=root.appendingPathComponent("colors.mov");try await movie(src)
        let hash=try digest(src),input=try await MediaIOConverter.open(src,in:root);defer{input.stage.discard()}
        try check(input.probe.kind == .video && input.probe.width==160 && input.probe.height==96,"video metadata")
        let remux=try await MediaIOConverter.convertVideo(input,container:.mp4,mode:.remux,in:root)
        try check(remux.pendingRetirement==nil,"unexpected remux staging retirement failure")
        let gen=AVAssetImageGenerator(asset:AVURLAsset(url:remux.url));gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
        for (frame,color) in [(2,0),(12,1),(22,2)] {
            let image=try await gen.image(at:CMTime(value:Int64(frame),timescale:30))
            try check(CMTimeCompare(image.actualTime,CMTime(value:Int64(frame),timescale:30))==0,"remux frame PTS")
            let c=try pixel(image.image,x:80,y:48);try check(c[color]>160 && (0..<3).filter{$0 != color}.allSatisfy{c[$0]<100},"remux decoded color changed")
        }
        let audioSource=root.appendingPathComponent("diagnostic.mp4")
        try await movieWithAudio(src,to:audioSource,root:root)
        let audioInput=try await MediaIOConverter.open(audioSource,in:root);defer{audioInput.stage.discard()}
        let moved=try await MediaIOConverter.convertVideo(audioInput,container:.mov,mode:.remux,in:root)
        let reencoded=try await MediaIOConverter.convertVideo(audioInput,container:.mp4,mode:.h264,in:root)
        let sourceStereo=try await stereoWitness(audioSource)
        let movedStereo=try await stereoWitness(moved.url)
        let encodedStereo=try await stereoWitness(reencoded.url)
        try check(try digest(src)==hash,"video original changed")
        let multi=try await multiTrackRefusal(picture:src,first:audioSource,root:root)
        return ["multi_track_refusal":multi,"MOV_to_MP4_remux":true,"decoded_color_pts_probes":3,"remux_ms":remux.seconds*1000,"MP4_to_MOV_audio_PCM":true,"H264_reencode_audio_PCM":true,"stereo_RMS_source_LR_LR":sourceStereo,"stereo_RMS_remux_LR_LR":movedStereo,"stereo_RMS_encode_LR_LR":encodedStereo,"scope":"synthetic H.264 and staggered stereo diagnostic PCM; multichannel layouts, HDR/HEVC/physical-device performance separate"]
    }
}
