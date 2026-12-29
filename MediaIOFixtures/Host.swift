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
        let p=try image(png.url);try check(p.width==80 && p.height==48,"PNG resolution changed")
        let transparent=try pixel(p,x:65,y:20),red=try pixel(p,x:15,y:20)
        try check(transparent[3]==0 && red[0]>200 && red[3]>240,"PNG alpha/color lost")
        var refused=false
        do {_=try await MediaIOConverter.convertPhoto(input,format:.jpeg,alpha:.preserve,in:root)}catch MediaIOIssue.alpha{refused=true}
        try check(refused,"opaque format silently discarded alpha")
        let jpg=try await MediaIOConverter.convertPhoto(input,format:.jpeg,alpha:.flattenWhite,in:root)
        let j=try image(jpg.url),white=try pixel(j,x:65,y:20)
        try check(j.width==80 && j.height==48 && white.prefix(3).allSatisfy{$0>235},"white matte or resolution invalid")
        var optional:[String:String]=[:]
        for format in [MediaIOImageFormat.tiff,.heic] {
            guard MediaIOConverter.imageFormats().contains(format) else {optional[format.rawValue]="not advertised";continue}
            do { let out=try await MediaIOConverter.convertPhoto(input,format:format,alpha:.flattenWhite,in:root);let i=try image(out.url);try check(i.width==80 && i.height==48,"optional format dimensions");optional[format.rawValue]="native encoded and decoded" }
            catch is CancellationError {throw CancellationError()}
            catch {optional[format.rawValue]="not qualified: \(error.localizedDescription)"}
        }
        try check(try digest(source)==before,"image original changed")
        return ["PNG_alpha":true,"JPEG_explicit_matte":true,"content_detection":true,"formats_reported":MediaIOConverter.imageFormats().map(\.rawValue),"optional_formats":optional,"png_ms":png.seconds*1000,"jpeg_ms":jpg.seconds*1000]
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
    private static func movieWithAudio(_ picture:URL,to output:URL,root:URL) async throws {
        let wav=root.appendingPathComponent("diagnostic.wav")
        guard let format=AVAudioFormat(commonFormat:.pcmFormatFloat32,sampleRate:48000,channels:1,interleaved:false),
              let buffer=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:48000),let samples=buffer.floatChannelData?[0] else {throw Failure(message:"diagnostic PCM")}
        buffer.frameLength=48000
        for i in 0..<48000 { samples[i]=Float(0.15*sin(2*Double.pi*440*Double(i)/48000)) }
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
    private static func videoChecks(_ root:URL) async throws->[String:Any] {
        let src=root.appendingPathComponent("colors.mov");try await movie(src)
        let hash=try digest(src),input=try await MediaIOConverter.open(src,in:root);defer{input.stage.discard()}
        try check(input.probe.kind == .video && input.probe.width==160 && input.probe.height==96,"video metadata")
        let remux=try await MediaIOConverter.convertVideo(input,container:.mp4,mode:.remux,in:root)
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
        for result in [moved,reencoded] {
            let video=AVURLAsset(url:result.url)
            let tracks=try await video.loadTracks(withMediaType:.audio)
            guard let track=tracks.first,tracks.count==1 else{throw Failure(message:"audio track lost")}
            let reader=try AVAssetReader(asset:video),output=AVAssetReaderTrackOutput(track:track,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM])
            guard reader.canAdd(output)else{throw Failure(message:"audio readback output")};reader.add(output)
            guard reader.startReading(),let sample=output.copyNextSampleBuffer(),CMSampleBufferGetNumSamples(sample)>0 else{throw Failure(message:"audio PCM absent")};reader.cancelReading()
        }
        try check(try digest(src)==hash,"video original changed")
        return ["MOV_to_MP4_remux":true,"decoded_color_pts_probes":3,"remux_ms":remux.seconds*1000,"MP4_to_MOV_audio_PCM":true,"H264_reencode_audio_PCM":true,"scope":"synthetic H.264 and diagnostic PCM; HDR/HEVC/physical-device performance separate"]
    }
}
