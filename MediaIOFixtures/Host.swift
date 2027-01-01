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
            var errors:[String]=[]
            // Each independent witness gets its own owned workspace; a failed
            // synthetic writer must not suppress the pre-authored codec corpus.
            // Every lane is still mandatory and a failure keeps the run red.
            func lane(_ name:String,_ run:@MainActor (URL) async throws->[String:Any]) async throws {
                try Task.checkCancellation()
                let workspace=root.appendingPathComponent(name,isDirectory:true)
                try FileManager.default.createDirectory(at:workspace,withIntermediateDirectories:false)
                do {
                    let result=try await run(workspace)
                    details[name]=result
                    if name=="vfr_remux",result["ok"] as? Bool != true {
                        errors.append("VFR remux diagnostic failed; see stage and actual source witness.")
                    }
                    if name=="codec_seek",result["all_passed"] as? Bool != true {
                        errors.append("Codec diagnostic failed; see per-format results.")
                    }
                    if name=="interrupted_video",result["no_incomplete_publication"] as? Bool != true {
                        errors.append("Interrupted input produced an incomplete admitted output.")
                    }
                } catch is CancellationError {throw CancellationError()}
                catch let failure as MediaIOStageRetirementFailure {throw failure}
                catch {
                    details[name]=["ok":false,"error":error.localizedDescription]
                    errors.append("\(name): \(error.localizedDescription)")
                }
            }
            try await lane("vfr_remux"){try await vfrRemuxChecks($0)}
            try await lane("photo_orientation"){try await photoOrientationChecks($0)}
            try await lane("codec_seek"){try await codecSeekChecks($0)}
            try await lane("ebml_refusal"){try await ebmlRefusalChecks($0)}
            try await lane("interrupted_video"){try await interruptedVideoChecks($0)}
            try await lane("copy_benchmark"){try copyBenchmark($0)}
            try await lane("photos"){try await photoChecks($0)}
            try await lane("video"){try await videoChecks($0)}
            try await lane("storage_fault"){try await storageFaultChecks($0)}
            details["ok"]=errors.isEmpty
            if !errors.isEmpty {details["errors"]=errors;details["error"]=errors.joined(separator:" | ")}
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
    private static func pixel(_ image:CGImage,x:Int,y:Int,space:CGColorSpace=CGColorSpaceCreateDeviceRGB())throws->[UInt8] {
        var values=[UInt8](repeating:0,count:4)
        guard image.width>x,image.height>y,let crop=image.cropping(to:CGRect(x:x,y:y,width:1,height:1)) else {throw Failure(message:"invalid pixel")}
        let ok=values.withUnsafeMutableBytes{raw->Bool in
            guard let c=CGContext(data:raw.baseAddress,width:1,height:1,bitsPerComponent:8,bytesPerRow:4,space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue) else{return false}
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
    /// Source-only conversion must preserve real VFR presentation times,
    /// display rotation and shifted stereo. No editor/timeline renderer.
    private static func vfrRemuxChecks(_ root:URL) async throws->[String:Any] {
        let corpus=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
            .appendingPathComponent("CodecCorpus",isDirectory:true)
        let src=corpus.appendingPathComponent("vfr-rotated-offset.mp4")
        let hash="303a4d8340df06c2683073790ec5f0106f30733d0363a68d648a15de13fabe46"
        try check(try digest(src)==hash,"VFR source hash")
        // Authored subset of the existing 30 fps test corpus; not a new
        // guessed evenly-spaced time grid. These are stored source indices.
        let indices=[0,1,3,7,10,12,17,20,24,29,30,34,40,41,49,50,59,60,67,70,78,80,89]
        let colors=[[230,12,12],[12,230,12],[12,12,230],[230,230,12],[230,12,230],[12,230,230],[230,120,12],[120,12,230],[12,120,230]]
        func inspect(_ url:URL,traceOpening:Bool=false) async throws -> (witness:[String:Any],transform:CGAffineTransform,audioStart:Double,audioDuration:Double,levels:[Double]) {
            let asset=AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true,
                AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
            let videos=try await asset.loadTracks(withMediaType:.video),audios=try await asset.loadTracks(withMediaType:.audio)
            guard videos.count==1,audios.count==1,let video=videos.first,let audio=audios.first else{throw Failure(message:"VFR track shape")}
            let transform=try await video.load(.preferredTransform),size=try await video.load(.naturalSize)
            let displayed=CGRect(origin:.zero,size:size).applying(transform).standardized.size
            try check(displayed.width==96 && displayed.height==160 && size.width==160 && size.height==96,"VFR portrait transform")
            let duration=try await asset.load(.duration).seconds
            try check(abs(duration-3)<=0.001,"VFR duration")
            let reader=try AVAssetReader(asset:asset)
            let output=AVAssetReaderTrackOutput(track:video,outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
            output.alwaysCopiesSampleData=false
            try check(reader.canAdd(output),"VFR reader")
            reader.add(output)
            try check(reader.startReading(),"VFR reader start")
            defer{if reader.status == .reading {reader.cancelReading()}}
            var times:[Double]=[],maxError=0.0
            while let sample=output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                let n=times.count
                guard n<indices.count,let buffer=CMSampleBufferGetImageBuffer(sample),
                      CVPixelBufferGetWidth(buffer)==160,CVPixelBufferGetHeight(buffer)==96,
                      CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
                      CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else{throw Failure(message:"VFR frame shape/count")}
                defer{CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
                guard let base=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) else{throw Failure(message:"VFR raster")}
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                func rgb(_ x:Int,_ y:Int)->[Int] {
                    let i=y*stride+x*4;return [Int(base[i+2]),Int(base[i+1]),Int(base[i])]
                }
                let index=indices[n],expected=colors[index/10],col=index%10
                let t=CMSampleBufferGetPresentationTimeStamp(sample).seconds,error=abs(t-Double(index)/30)
                try check(t.isFinite && error<=0.001,"VFR PTS mismatch at source frame \(index): \(t)")
                let center=rgb(80,48),patch=rgb(14+14*col,16),neighbor=rgb(14+14*((col+1)%10),16)
                try check(zip(center,expected).allSatisfy{abs($0.0-$0.1)<=32} && patch.allSatisfy{$0>=200}
                    && zip(neighbor,expected).allSatisfy{abs($0.0-$0.1)<=32},"VFR marker mismatch at source frame \(index)")
                maxError=max(maxError,error);times.append(t)
            }
            try check(reader.status == .completed && times.count==indices.count,"VFR sample coverage")
            let range=try await audio.load(.timeRange)
            let formats=try await audio.load(.formatDescriptions)
            try check(!formats.isEmpty && formats.allSatisfy{ desc in
                guard let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(desc) else{return false}
                return asbd.pointee.mSampleRate==48_000 && asbd.pointee.mChannelsPerFrame==2
            },"VFR expected AAC source clock")
            let levels=try await stereoLevels(asset:asset,track:audio,windows:[0.46..<0.59,0.96..<1.09])
            let quiet=try await stereoLevels(asset:asset,track:audio,windows:[0.32..<0.40,0.81..<0.89])
            try check(levels[0]>0.05 && levels[1]<0.025 && levels[2]<0.025 && levels[3]>0.05
                && quiet.allSatisfy{$0<0.025},"VFR shifted stereo witness: \(levels), quiet \(quiet)")
            try check(range.start.seconds.isFinite && range.duration.seconds.isFinite && range.duration.seconds>0,"VFR audio range")
            var witness:[String:Any]=["frames":times.count,"source_indices":indices,"pts":times,"max_pts_error_ms":maxError*1000,
                "duration":duration,"display_width":Int(displayed.width),"display_height":Int(displayed.height),
                "audio_start":range.start.seconds,"audio_duration":range.duration.seconds,
                "active_LR_LR":levels,"quiet_LR_LR":quiet]
            if traceOpening {
                // Source MP4 has a known 278 ms empty edit, followed by its
                // real AAC interval; track.timeRange includes that empty edit.
                // Independently replay the exact old guard, then read at the
                // authored nonempty edit start, without using the new helper.
                let segments=try await audio.load(.segments)
                try check(segments.count<=32,"VFR fixture segment bound")
                let mappings=segments.map { segment -> [String:Any] in
                    let target=segment.timeMapping.target
                    return ["empty":segment.isEmpty,"start":target.start.seconds,"duration":target.duration.seconds]
                }
                func attempt(_ selected:CMTimeRange)throws->[String:Any] {
                    let pcmReader=try AVAssetReader(asset:asset)
                    let pcm=AVAssetReaderTrackOutput(track:audio,outputSettings:[AVFormatIDKey:kAudioFormatLinearPCM])
                    pcm.alwaysCopiesSampleData=false
                    try check(pcmReader.canAdd(pcm),"VFR opening PCM reader")
                    pcmReader.add(pcm);pcmReader.timeRange=selected
                    defer{pcmReader.cancelReading()}
                    let began=pcmReader.startReading()
                    let sample=began ? pcm.copyNextSampleBuffer():nil
                    try Task.checkCancellation()
                    let n=sample.map{CMSampleBufferGetNumSamples($0)} ?? 0
                    let block=sample.flatMap{CMSampleBufferGetDataBuffer($0)} != nil
                    var channels=0
                    if let sample,let description=CMSampleBufferGetFormatDescription(sample),
                       let asbd=CMAudioFormatDescriptionGetStreamBasicDescription(description){
                        channels=Int(asbd.pointee.mChannelsPerFrame)
                    }
                    var result:[String:Any]=["start":selected.start.seconds,"duration":selected.duration.seconds,
                        "began":began,"sample_count":n,"data_block":block,"channels":channels,
                        "status":pcmReader.status.rawValue,"ok":began && n>0 && block && channels==2]
                    if let sample {
                        let pts=CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        if pts.isFinite{result["sample_pts"]=pts}
                    }
                    if let error=pcmReader.error {let e=error as NSError;result["domain"]=e.domain;result["code"]=e.code}
                    return result
                }
                let old=try attempt(CMTimeRange(start:range.start,duration:CMTimeMinimum(range.duration,CMTime(value:1,timescale:5))))
                let authored=try attempt(CMTimeRange(start:CMTime(value:278,timescale:1000),duration:CMTime(value:1,timescale:5)))
                let leading=segments.contains{segment in
                    segment.isEmpty && abs(segment.timeMapping.target.start.seconds)<=0.001 &&
                    abs(segment.timeMapping.target.duration.seconds-0.278)<=0.001
                }
                let real=segments.contains{segment in
                    !segment.isEmpty && abs(segment.timeMapping.target.start.seconds-0.278)<=0.001 &&
                    segment.timeMapping.target.duration.seconds>0.2
                }
                let noEarlyMapping=segments.filter{!$0.isEmpty}.allSatisfy{segment in
                    segment.timeMapping.target.start.seconds>=0.2
                }
                witness["opening_probe"]=["mappings":mappings,"explicit_empty_edit":leading,
                    "no_early_nonempty_mapping":noEarlyMapping,"old_200ms":old,"authored_200ms":authored,
                    "ok":noEarlyMapping && real && (old["ok"] as? Bool == false) && (authored["ok"] as? Bool == true)]
            }
            return (witness,transform,range.start.seconds,range.duration.seconds,levels)
        }
        let base=try await inspect(src,traceOpening:true)
        guard let opening=base.witness["opening_probe"] as? [String:Any],opening["ok"] as? Bool == true else{
            return ["ok":false,"source":base.witness,"stage":"source_probe","detail":"Old refusal / positive authored edit probe did not reproduce."]
        }
        let fm=FileManager.default,before=Set(try fm.contentsOfDirectory(atPath:root.path))
        let input:MediaIOInput
        do {input=try await MediaIOConverter.open(src,in:root)}
        catch {
            if error is CancellationError || error is MediaIOStageRetirementFailure {throw error}
            let e=error as NSError
            try check(try digest(src)==hash && Set(try fm.contentsOfDirectory(atPath:root.path))==before,"VFR admission leaked/changed source")
            return ["ok":false,"source":base.witness,"stage":"open","domain":e.domain,"code":e.code,"detail":e.localizedDescription]
        }
        try check(input.probe.width==96 && input.probe.height==160,"VFR admission displayed geometry")
        let out:MediaIOReceipt
        let admitted=Set(try fm.contentsOfDirectory(atPath:root.path))
        do {out=try await MediaIOConverter.convertVideo(input,container:.mov,mode:.remux,in:root)}
        catch {
            if error is CancellationError || error is MediaIOStageRetirementFailure {throw error}
            let e=error as NSError
            try check(Set(try fm.contentsOfDirectory(atPath:root.path))==admitted,"VFR remux failure leaked output")
            try input.stage.discardChecked()
            try check(try digest(src)==hash && Set(try fm.contentsOfDirectory(atPath:root.path))==before,"VFR remux leaked/changed source")
            return ["ok":false,"source":base.witness,"stage":"remux","domain":e.domain,"code":e.code,"detail":e.localizedDescription]
        }
        let actual=try await inspect(out.url)
        try check(base.transform==actual.transform,"VFR changed transform")
        // A separate reference remux retained decoded PCM exactly while the
        // container's AAC end metadata moved by 5.334 ms. Permit at most one
        // 1024-sample AAC packet at the known 48 kHz rate, never a shifted
        // start; active/quiet witnesses independently anchor the pulses.
        let audioDurationDelta=abs(base.audioDuration-actual.audioDuration)
        try check(abs(base.audioStart-actual.audioStart)<=0.001 && audioDurationDelta<=1024.0/48_000+0.001,"VFR remux changed audio range")
        try check(zip(base.levels,actual.levels).allSatisfy{abs($0.0-$0.1)<=0.005},"VFR remux changed audio energy")
        try check(out.pendingRetirement==nil,"VFR pending retirement")
        try check(try out.output.release() == .removed,"VFR output release")
        try input.stage.discardChecked()
        try check(try digest(src)==hash && Set(try fm.contentsOfDirectory(atPath:root.path))==before,"VFR original/stage changed")
        return ["ok":true,"source":base.witness,"mov":actual.witness,"audio_duration_delta_ms":audioDurationDelta*1000,"original_unchanged":true,
                "scope":"Exact authored variable-frame source-to-MOV passthrough PTS, rotated geometry and shifted stereo; no reencode or general VFR claim."]
    }

    private static func photoOrientationChecks(_ root:URL) async throws->[String:Any] {
        // Distinct corner colors generated on-device, with independently known
        // EXIF permutations. Read the stored (untransformed) raster first;
        // never use the same ImageIO orientation transform as the oracle.
        let colors:[[Int]]=[[255,0,0],[0,255,0],[0,0,255],[255,255,0]]
        func corners(_ bitmap:CGImage)throws->[[Int]] {
            guard let sRGB=CGColorSpace(name:CGColorSpace.sRGB) else{throw Failure(message:"sRGB unavailable")}
            let coords=[(8,8),(bitmap.width-9,8),(8,bitmap.height-9),(bitmap.width-9,bitmap.height-9)]
            return try coords.map {x,y in try pixel(bitmap,x:x,y:y,space:sRGB).prefix(3).map{Int($0)}}
        }
        func identify(_ rgb:[Int])throws->Int {
            let matches=colors.indices.filter {i in zip(rgb,colors[i]).allSatisfy{abs($0.0-$0.1)<=24}}
            guard matches.count==1,let first=matches.first else{throw Failure(message:"orientation color marker missing")}
            return first
        }
        func tags(_ url:URL)throws->[CFString:Any] {
            guard let source=CGImageSourceCreateWithURL(url as CFURL,nil),
                  let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any] else{throw Failure(message:"orientation metadata")}
            return properties
        }
        let cases:[(Int,Int,Int,[Int])]=[
            (80,48,1,[0,1,2,3]),(80,48,2,[1,0,3,2]),(48,48,3,[3,2,1,0]),(80,48,4,[2,3,0,1]),
            (48,48,5,[0,2,1,3]),(80,48,6,[2,0,3,1]),(48,48,7,[3,1,2,0]),(80,48,8,[1,3,0,2])
        ]
        let fm=FileManager.default
        var rows:[[String:Any]]=[]
        for (w,h,orientation,permutation) in cases {
            try Task.checkCancellation()
            let source=root.appendingPathComponent("orientation-\(orientation).tiff")
            guard let space=CGColorSpace(name:CGColorSpace.sRGB),
                  let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                  space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue)else{throw Failure(message:"orientation context")}
            for i in 0..<4 {
                let rgb=colors[i]
                c.setFillColor(red:CGFloat(rgb[0])/255,green:CGFloat(rgb[1])/255,blue:CGFloat(rgb[2])/255,alpha:1)
                c.fill(CGRect(x:(i%2)*(w/2),y:(i/2)*(h/2),width:w/2,height:h/2))
            }
            guard let bitmap=c.makeImage(),let writer=CGImageDestinationCreateWithURL(source as CFURL,UTType.tiff.identifier as CFString,1,nil)else{throw Failure(message:"orientation source writer")}
            CGImageDestinationAddImage(writer,bitmap,[kCGImagePropertyOrientation:orientation] as CFDictionary)
            try check(CGImageDestinationFinalize(writer),"oriented source encode")
            let tag=try tags(source)[kCGImagePropertyOrientation]
            try check(tag == nil ? orientation==1 : (tag as? Int)==orientation,"fixture orientation tag missing: \(orientation)")
            let raw=try image(source)
            try check(raw.width==w && raw.height==h,"untransformed input raster dimensions")
            let rawMarkers=try corners(raw).map(identify)
            try check(Set(rawMarkers).count==4,"orientation fixture must have four distinct raw corners")
            let expected=permutation.map{rawMarkers[$0]}
            let hash=try digest(source),before=Set(try fm.contentsOfDirectory(atPath:root.path))
            let input=try await MediaIOConverter.open(source,in:root)
            for format in [MediaIOImageFormat.png,.jpeg] {
                let label="EXIF \(orientation) → \(format.rawValue)"
                let out=try await MediaIOConverter.convertPhoto(input,format:format,alpha:.preserve,in:root)
                let decoded=try image(out.url),attrs=try tags(out.url)
                let outputTag=attrs[kCGImagePropertyOrientation]
                try check(outputTag == nil || (outputTag as? Int)==1,"\(label): orientation retained instead of normalized")
                let expectedWidth=orientation>=5 ? h:w,expectedHeight=orientation>=5 ? w:h
                try check(decoded.width==expectedWidth && decoded.height==expectedHeight,"\(label): orientation changed displayed size")
                let actual=try corners(decoded).map(identify)
                try check(actual==expected,"\(label): expected \(expected), got \(actual)")
                try check(out.pendingRetirement==nil,"orientation result pending retirement")
                try check(try out.output.release() == .removed,"orientation output release")
                rows.append(["format":format.rawValue,"source_orientation":orientation,"raw_markers":rawMarkers,"expected":expected,"actual":actual,
                             "width":decoded.width,"height":decoded.height,"output_orientation":outputTag as? Int ?? 1])
            }
            try input.stage.discardChecked()
            try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"orientation left stages/results")
            try check(try digest(source)==hash,"orientation original changed")
        }
        return ["ok":true,"cases":rows,"count":rows.count,"originals_unchanged":true]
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
            guard input.isReadyForMoreMediaData,let pool=adapter.pixelBufferPool else{
                let error=writer.error as NSError?
                throw Failure(message:"synthetic video writer stalled at frame \(i)/30; status \(writer.status.rawValue), ready \(input.isReadyForMoreMediaData), pool \(adapter.pixelBufferPool != nil), writer error \(error?.domain ?? "none")/\(error?.code ?? 0): \(error?.localizedDescription ?? "none")")
            }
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
    private static func stereoLevels(asset video:AVURLAsset,track:AVAssetTrack,windows:[Range<Double>]=[0.16..<0.29,0.66..<0.79]) async throws->[Double] {
        try check(windows.count==2,"stereo fixture windows")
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
                let window=windows[0].contains(t) ? 0 : windows[1].contains(t) ? 1 : -1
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

    // Review-only diagnostic corpus: original test clips copied into Documents by the fixture workflow.
    // These are not shipping app resources or a third-party decoder.
    private static func ebmlRefusalChecks(_ root:URL) async throws->[String:Any] {
        let corpus=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
            .appendingPathComponent("CodecCorpus",isDirectory:true)
        let fm=FileManager.default
        let before=Set(try fm.contentsOfDirectory(atPath:root.path))
        let specs:[(String,MediaIOEBMLProbe.DocumentType,String,String?)]=[
            ("sample-av1.webm",.webm,"V_AV1",nil),
            ("sample-vp8.webm",.webm,"V_VP8",nil),
            ("sample-vp9.webm",.webm,"V_VP9",nil),
            ("sample-ffv1.mkv",.matroska,"V_MS/VFW/FOURCC","FFV1")]
        func refused(_ url:URL, limit:Int64?=nil,
                     callback:(@MainActor (MediaIOEBMLProbe.StagedInspection)->Void)?=nil) async throws -> NSError {
            let admitted:MediaIOInput
            do { admitted=try await MediaIOConverter.open(url,in:root,writeLimit:limit,onVideoRefusal:callback) }
            catch {
                if error is MediaIOStageRetirementFailure || error is CancellationError { throw error }
                return error as NSError
            }
            try admitted.stage.discardChecked()
            throw Failure(message:"Unexpected native admission for refusal fixture")
        }
        var witnesses:[[String:Any]]=[]
        for (name,type,codec,fourCC) in specs {
            let url=corpus.appendingPathComponent(name), hash=try digest(url)
            let baseline=try await refused(url)
            try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"baseline leaked stage")
            var events:[MediaIOEBMLProbe.StagedInspection]=[]
            var callbackSawRetiredStage=false
            let diagnosed=try await refused(url,callback:{ witness in
                events.append(witness)
                callbackSawRetiredStage=(try? Set(fm.contentsOfDirectory(atPath:root.path)))==before
            })
            try check(baseline.domain==diagnosed.domain && baseline.code==diagnosed.code,"diagnostic changed native error")
            try check(events.count==1 && callbackSawRetiredStage,"missing/duplicate diagnostic or stage not retired")
            guard let observed=events.first,let evidence=observed.evidence,let tracks=evidence.tracks else{throw Failure(message:"missing staged EBML evidence")}
            try check(evidence.documentType==type && tracks.count==1 && tracks[0].codecID==codec && tracks[0].declaredVFWFourCC==fourCC,"codec declaration mismatch")
            let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? -1
            try check(observed.bytesRead==min(size,MediaIOEBMLProbe.maximumPrefixBytes),"unbounded EBML read")
            let unchanged=try digest(url)==hash
            try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before && unchanged,"diagnostic leaked a stage or changed original")
            witnesses.append(["file":name,"domain":diagnosed.domain,"code":diagnosed.code,"codec_declaration":codec,"VFW_fourCC":fourCC ?? "","bytes_read":observed.bytesRead,"after_retirement":callbackSawRetiredStage])
        }
        var unrelated=0
        let webm=corpus.appendingPathComponent("sample-av1.webm")
        let copyError=try await refused(webm,limit:0,callback:{_ in unrelated+=1})
        let expectedCopyError=MediaIOIssue.storageLimit as NSError
        try check(copyError.code==expectedCopyError.code && copyError.domain==expectedCopyError.domain && unrelated==0,"copy refusal generated codec metadata")
        let unrelatedMovie=corpus.appendingPathComponent("sample-av1.mp4")
        let unrelatedBaseline=try await refused(unrelatedMovie)
        let unrelatedDiagnostic=try await refused(unrelatedMovie,callback:{_ in unrelated+=1})
        try check(unrelatedDiagnostic.domain==unrelatedBaseline.domain && unrelatedDiagnostic.code==unrelatedBaseline.code && unrelated==0,"non-EBML refusal gained false evidence")
        // Actual native video and still admission must never emit a refusal.
        let control=corpus.appendingPathComponent("control-h264.mp4")
        let movie=try await MediaIOConverter.open(control,in:root,onVideoRefusal:{_ in unrelated+=1})
        try check(movie.probe.kind == .video,"native control admission")
        try movie.stage.discardChecked()
        let photoURL=root.appendingPathComponent("refusal-control.png")
        try alphaControl(photoURL,translucent:false)
        let photo=try await MediaIOConverter.open(photoURL,in:root,onVideoRefusal:{_ in unrelated+=1})
        try check(photo.probe.kind == .image,"native photo control admission")
        try photo.stage.discardChecked();try fm.removeItem(at:photoURL)
        let canceled=await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            do {let unexpected=try await MediaIOConverter.open(webm,in:root,onVideoRefusal:{_ in unrelated+=1});try unexpected.stage.discardChecked();return false}
            catch is CancellationError {return true}
            catch {return false}
        }.value
        try check(canceled && unrelated==0 && Set(try fm.contentsOfDirectory(atPath:root.path))==before,"cancellation/control diagnostic or stage leak")
        return ["ok":true,"native_refusals":witnesses,"copy_nonEBML_photo_video_cancel_no_diagnostic":true,"scope":"Declarations only; not decoder or playback capability."]
    }

    private static func codecSeekChecks(_ root:URL) async throws->[String:Any] {
        let corpus=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
            .appendingPathComponent("CodecCorpus",isDirectory:true)
        let specs:[(String,String)]=[
            ("control-h264.mp4","2e85f360fc16156661c88febd472b534daf59c2c92f9e3da0015dedfe5554365"),
            ("sample-av1.mp4","b9b5b67a255436e9f9b78016dc90b32dcdc05c7086c4a1a843d8e5c29a5b01b8"),
            ("sample-av1.webm","5ec6b9effa292011a4c4ca6a9d21bc887955efa0264a11408d039f1f89b36d41"),
            ("sample-ffv1.mkv","255098222c49e8be70d9a82381a1bb392b3a1580e569f888056ddb1e6402ccae"),
            ("sample-hevc.mp4","2a5d9a207fc440d546fd35142965e9f7cfd9cc35c167ac8190b4d648dc03f292"),
            ("sample-prores.mov","efe9e777f750900fbd7ae574472a9c78cf45273d089fdd55d2d22bf5213a05de"),
            ("sample-vp8.webm","a8f876e56740e9821cd7cf92d56dc009aa1e6031ee72a88c3f41c132a9128bdd"),
            ("sample-vp9.webm","62acfa52267cfd343aa9a23208a52b75a82d398b30e4193f767d5d3407881185"),
        ]
        let seekOrder=[70,12,43,82,29,30,31,59,60,61,0,89]
        let colors:[[Int]]=[[230,12,12],[12,230,12],[12,12,230],[230,230,12],[230,12,230],[12,230,230],[230,120,12],[120,12,230],[12,120,230]]
        func verifyPixels(_ frame:Int,lane:String,pts:CMTime,_ read:(Int,Int)throws->[Int]) throws {
            let expected=colors[frame/10],col=frame%10
            let center=try read(80,48),patch=try read(14+14*col,16),neighbor=try read(14+14*((col+1)%10),16)
            let detail="\(lane) frame \(frame) PTS \(pts.value)/\(pts.timescale); expected RGB \(expected), center \(center), patch \(patch), neighbor \(neighbor)"
            try check(center.count==3 && zip(center,expected).allSatisfy{abs($0.0-$0.1)<=32},"codec center color mismatch: \(detail)")
            try check(patch.count==3 && patch.allSatisfy{$0>=200},"codec moving patch missing: \(detail)")
            try check(neighbor.count==3 && zip(neighbor,expected).allSatisfy{abs($0.0-$0.1)<=32},"codec stale patch: \(detail)")
        }
        let fm=FileManager.default
        var results:[[String:Any]]=[]
        var allPassed=true
        for (name,hash) in specs {
            try Task.checkCancellation()
            let source=corpus.appendingPathComponent(name)
            try check(try digest(source)==hash,"codec fixture digest mismatch: \(name)")
            let before=Set(try fm.contentsOfDirectory(atPath:root.path))
            let started=ProcessInfo.processInfo.systemUptime
            let input:MediaIOInput
            do {input=try await MediaIOConverter.open(source,in:root)}
            catch {
                if error is CancellationError || error is MediaIOStageRetirementFailure {throw error}
                // An admission failure on this runtime is an observation, not proof the codec
                // is universally unsupported. The required H.264 control cannot be skipped.
                let e=error as NSError
                if name == "control-h264.mp4" {allPassed=false}
                try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"refused codec left files")
                try check(try digest(source)==hash,"refused codec original changed")
                results.append(["file":name,"admission":"refused","domain":e.domain,"code":e.code,"detail":e.localizedDescription])
                continue
            }
            var phase="staged input",sequentialFrames=0,seekCount=0
            do {
                try check(input.probe.kind == .video && input.probe.width==160 && input.probe.height==96,"codec staged dimensions")
                try check(try digest(input.stage.file)==hash,"codec staged bytes changed")
                let asset=AVURLAsset(url:input.stage.file,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true,
                    AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
                try check(asset.referenceRestrictions == .forbidAll,"codec asset restrictions")
                let tracks=try await asset.load(.tracks)
                try check(tracks.count==1 && tracks[0].mediaType == .video,"codec fixture track shape")
                phase="sequential decode"
                let reader=try AVAssetReader(asset:asset)
                let output=AVAssetReaderTrackOutput(track:tracks[0],outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
                output.alwaysCopiesSampleData=false
                try check(reader.canAdd(output),"codec reader output not admitted")
                reader.add(output)
                try check(reader.startReading(),"codec reader start failed")
                defer{if reader.status == .reading {reader.cancelReading()}}
                var times:[CMTime]=[]
                var sequentialRGB:[Int:[[Int]]]=[:]
                var maximumError=0.0
                while let sample=output.copyNextSampleBuffer() {
                    try Task.checkCancellation()
                    let frame=times.count
                    try check(frame<90,"codec has more than 90 decoded frames")
                    let time=CMSampleBufferGetPresentationTimeStamp(sample)
                    let error=abs(time.seconds-Double(frame)/30)
                    try check(error.isFinite && error<=0.001,"codec decoded PTS mismatch")
                    maximumError=max(maximumError,error)
                    guard let buffer=CMSampleBufferGetImageBuffer(sample),
                          CVPixelBufferGetWidth(buffer)==160,CVPixelBufferGetHeight(buffer)==96,
                          CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
                          CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess else{throw Failure(message:"codec decoded buffer")}
                    do {
                        defer{CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
                        guard let base=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) else{throw Failure(message:"codec decoded base")}
                        let stride=CVPixelBufferGetBytesPerRow(buffer)
                        func read(_ x:Int,_ y:Int)->[Int] {let i=y*stride+x*4;return [Int(base[i+2]),Int(base[i+1]),Int(base[i])]}
                        try verifyPixels(frame,lane:"sequential",pts:time,read)
                        if seekOrder.contains(frame) {
                            let col=frame%10
                            sequentialRGB[frame]=[read(80,48),read(14+14*col,16),read(14+14*((col+1)%10),16)]
                        }
                    }
                    times.append(time);sequentialFrames=times.count
                }
                try check(reader.status == .completed && times.count==90,"codec sequential decode incomplete: \(times.count)/90; reader \(reader.status.rawValue)")
                phase="same-session seek"
                let generator=AVAssetImageGenerator(asset:asset)
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                var seeks:[[String:Any]]=[],colorFailures:[[String:Any]]=[],presentationDifferences:[[String:Any]]=[]
                // This untagged corpus has authored numeric RGB markers, not an
                // authored sRGB display reference. Match the seek image in its own
                // RGB space to the sequential decoder's numeric samples. In the
                // previous exact run, all six DeviceRGB failures matched the
                // sequential values exactly when read in the image's own space.
                // Keep the DeviceRGB/sRGB presentation discrepancy separately.
                for frame in seekOrder {
                    try Task.checkCancellation()
                    let requested=times[frame]
                    let image=try await generator.image(at:requested)
                    try check(CMTimeCompare(image.actualTime,requested)==0,"codec seek wanted \(frame) PTS \(requested.value)/\(requested.timescale), got \(image.actualTime.value)/\(image.actualTime.timescale)")
                    try check(image.image.width==160 && image.image.height==96,"codec seek dimensions")
                    guard let native=image.image.colorSpace,native.model == .rgb,
                          let srgb=CGColorSpace(name:CGColorSpace.sRGB),
                          let reference=sequentialRGB[frame] else{throw Failure(message:"codec numeric comparison space or reference absent")}
                    let col=frame%10,positions=[(80,48),(14+14*col,16),(14+14*((col+1)%10),16)]
                    func sample(_ graphic:CGImage,_ space:CGColorSpace)throws->[[Int]] {
                        try positions.map{try pixel(graphic,x:$0.0,y:$0.1,space:space).prefix(3).map{Int($0)}}
                    }
                    let nativeRGB=try sample(image.image,native)
                    let deviceRGB=try sample(image.image,CGColorSpaceCreateDeviceRGB())
                    let srgbRGB=try sample(image.image,srgb)
                    let fresh=AVAssetImageGenerator(asset:asset)
                    fresh.requestedTimeToleranceBefore = .zero;fresh.requestedTimeToleranceAfter = .zero
                    let independent=try await fresh.image(at:requested)
                    try check(CMTimeCompare(independent.actualTime,requested)==0 && independent.image.width==160 && independent.image.height==96,"codec fresh seek position or dimensions")
                    guard let freshSpace=independent.image.colorSpace,freshSpace.model == .rgb else{throw Failure(message:"codec fresh numeric comparison space absent")}
                    let freshRGB=try sample(independent.image,freshSpace)
                    let witness:[String:Any]=["frame":frame,"requested_seconds":requested.seconds,"actual_seconds":image.actualTime.seconds,
                        "image_space":String(describing:native.name),"fresh_space":String(describing:freshSpace.name),
                        "sequential_rgb":reference,"native_rgb":nativeRGB,"fresh_native_rgb":freshRGB,
                        "device_rgb":deviceRGB,"srgb":srgbRGB,"fresh_exact_pts":true]
                    do {
                        try verifyPixels(frame,lane:"same-session native RGB",pts:image.actualTime){x,y in try pixel(image.image,x:x,y:y,space:native).prefix(3).map{Int($0)}}
                        try verifyPixels(frame,lane:"fresh native RGB",pts:independent.actualTime){x,y in try pixel(independent.image,x:x,y:y,space:freshSpace).prefix(3).map{Int($0)}}
                        try check(nativeRGB==reference && freshRGB==reference,"codec same-space numeric mismatch frame \(frame): \(nativeRGB), \(freshRGB), reader \(reference)")
                        seeks.append(witness);seekCount=seeks.count
                    } catch {
                        var failure=witness;failure["error"]=error.localizedDescription;colorFailures.append(failure)
                    }
                    do {
                        try verifyPixels(frame,lane:"DeviceRGB presentation",pts:image.actualTime){x,y in try pixel(image.image,x:x,y:y).prefix(3).map{Int($0)}}
                        try verifyPixels(frame,lane:"sRGB presentation",pts:image.actualTime){x,y in try pixel(image.image,x:x,y:y,space:srgb).prefix(3).map{Int($0)}}
                    } catch {
                        var difference=witness;difference["error"]=error.localizedDescription;presentationDifferences.append(difference)
                    }
                }
                try input.stage.discardChecked()
                try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"codec test left files")
                try check(try digest(source)==hash,"codec original changed")
                if !colorFailures.isEmpty {allPassed=false}
                results.append(["file":name,"admission":colorFailures.isEmpty ? "accepted" : "accepted_but_unqualified",
                                "sequential_frames":times.count,"seek_checks":seeks,"seek_color_failures":colorFailures,
                                "presentation_differences":presentationDifferences,"presentation_qualified":false,
                                "seek_attempted":seeks.count+colorFailures.count,"max_pts_error_ms":maximumError*1000,"ms":(ProcessInfo.processInfo.systemUptime-started)*1000])
            } catch {
                let original=error
                do {try input.stage.discardChecked()}
                catch {throw Failure(message:"\(name): codec diagnostic cleanup failed: \(error.localizedDescription)")}
                if original is CancellationError || original is MediaIOStageRetirementFailure {throw original}
                try check(Set(try fm.contentsOfDirectory(atPath:root.path))==before,"failed codec diagnostic left files")
                try check(try digest(source)==hash,"failed codec original changed")
                allPassed=false
                results.append(["file":name,"admission":"accepted_but_unqualified","phase":phase,"sequential_frames_verified":sequentialFrames,"seek_checks_verified":seekCount,"error":original.localizedDescription])
            }
        }
        return ["results":results,"all_passed":allPassed && results.count==specs.count,"scope":"Local untagged silent fixture; authored numeric RGB markers, sequential AVAssetReader and exact same-session/fresh image-generator samples in each image’s own RGB space. Presentation differences retained; no display color fidelity, persistent AVPlayer playback, export, audio, or physical-device qualification."]
    }

    // Ordinary interrupted-copy pair, local original synthetic samples.
    // The full output must not lose frames or the distinctive late picture
    // solely because initial decode and container duration appeared valid.
    private static func interruptedVideoChecks(_ root:URL) async throws->[String:Any] {
        let corpus=try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
            .appendingPathComponent("CodecCorpus",isDirectory:true)
        let complete=corpus.appendingPathComponent("complete.mp4"),interrupted=corpus.appendingPathComponent("interrupted.mp4")
        let fullHash="732dab28ff6a61a6c0691f6a0fa95187498f8f8be57c6233ebd9a8a0b9dc2fbe"
        let partialHash="6b745381abcfb6a537ce8c012a44e392fb4e415d85b02dab94486d40f69475b3"
        try check(try digest(complete)==fullHash && digest(interrupted)==partialHash,"interrupted fixture hash")
        let fm=FileManager.default
        let workspace=root.appendingPathComponent("interrupted-fixture",isDirectory:true)
        try fm.createDirectory(at:workspace,withIntermediateDirectories:false)
        func inspect(_ url:URL) async throws->[String:Any] {
            let asset=AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true,
                AVURLAssetReferenceRestrictionsKey:AVAssetReferenceRestrictions.forbidAll.rawValue])
            try check(asset.referenceRestrictions == .forbidAll,"interrupted fixture restrictions")
            let duration=try await asset.load(.duration).seconds
            let tracks=try await asset.load(.tracks).filter{$0.mediaType == .video}
            guard tracks.count==1 else {throw Failure(message:"interrupted fixture video shape")}
            let reader=try AVAssetReader(asset:asset)
            let output=AVAssetReaderTrackOutput(track:tracks[0],outputSettings:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA])
            output.alwaysCopiesSampleData=false
            try check(reader.canAdd(output),"interrupted reader")
            reader.add(output)
            try check(reader.startReading(),"interrupted reader start")
            defer{if reader.status == .reading {reader.cancelReading()}}
            var count=0,maxError=0.0
            var firstMarkerMismatch:Int?=nil
            let colors:[[Int]]=[[230,12,12],[12,230,12],[12,12,230],[230,230,12],[230,12,230],[12,230,230],[230,120,12],[120,12,230],[12,120,230]]
            while let sample=output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                try check(count<91,"interrupted unexpected frame count")
                let error=abs(CMSampleBufferGetPresentationTimeStamp(sample).seconds-Double(count)/30)
                try check(error.isFinite,"interrupted invalid PTS")
                maxError=max(maxError,error)
                if count<90,let buffer=CMSampleBufferGetImageBuffer(sample),
                   CVPixelBufferGetWidth(buffer)==160,CVPixelBufferGetHeight(buffer)==96,
                   CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
                   CVPixelBufferLockBaseAddress(buffer,.readOnly)==kCVReturnSuccess {
                    defer{CVPixelBufferUnlockBaseAddress(buffer,.readOnly)}
                    if let base=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) {
                        let stride=CVPixelBufferGetBytesPerRow(buffer)
                        func rgb(_ x:Int,_ y:Int)->[Int] {
                            let i=y*stride+x*4;return [Int(base[i+2]),Int(base[i+1]),Int(base[i])]
                        }
                        let expected=colors[count/10],col=count%10
                        let center=rgb(80,48),patch=rgb(14+14*col,16),neighbor=rgb(14+14*((col+1)%10),16)
                        let matches=zip(center,expected).allSatisfy{abs($0.0-$0.1)<=32} &&
                            patch.allSatisfy{$0>=200} && zip(neighbor,expected).allSatisfy{abs($0.0-$0.1)<=32}
                        if !matches && firstMarkerMismatch==nil{firstMarkerMismatch=count}
                    } else if firstMarkerMismatch==nil{firstMarkerMismatch=count}
                } else if firstMarkerMismatch==nil{firstMarkerMismatch=count}
                count+=1
            }
            let readerComplete=reader.status == .completed
            let gen=AVAssetImageGenerator(asset:asset)
            gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero
            let time=CMTime(value:81,timescale:30)
            var late=false
            do {
                let frame=try await gen.image(at:time)
                let c=try pixel(frame.image,x:80,y:48),patch=try pixel(frame.image,x:28,y:16)
                late=CMTimeCompare(frame.actualTime,time)==0 && abs(Int(c[0])-12)<=32 &&
                    abs(Int(c[1])-120)<=32 && abs(Int(c[2])-230)<=32 && patch.prefix(3).allSatisfy{$0>=200}
            } catch {try Task.checkCancellation()}
            return ["frames":count,"duration_seconds":duration.isFinite ? duration : -1,
                    "max_pts_error_ms":maxError*1000,"reader_completed":readerComplete,"late_picture_verified":late,
                    "first_marker_mismatch":firstMarkerMismatch ?? -1,
                    "complete":readerComplete && count==90 && firstMarkerMismatch==nil && maxError<=0.001 && late && abs(duration-3)<=0.001]
        }
        let positive=try await inspect(complete)
        try check(positive["complete"] as? Bool == true,"complete interruption control failed")
        var witnesses:[[String:Any]]=[]
        var safe=true
        for (src,name) in [(complete,"complete"),(interrupted,"interrupted")] {
            let before=Set(try fm.contentsOfDirectory(atPath:workspace.path))
            let input:MediaIOInput
            do {input=try await MediaIOConverter.open(src,in:workspace)}
            catch {
                if error is CancellationError || error is MediaIOStageRetirementFailure {throw error}
                try check(name=="interrupted","positive control admission refused")
                try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==before,"interrupted admission left files")
                let e=error as NSError
                witnesses.append(["source":name,"admission":"refused","domain":e.domain,"code":e.code])
                continue
            }
            // First-picture-only admission is not treated as full-file integrity.
            let stageBefore=Set(try fm.contentsOfDirectory(atPath:workspace.path))
            for (mode,container,label) in [(MediaIOVideoMode.remux,MediaIOVideoContainer.mov,"remux"),(.h264,.mp4,"h264")] {
                try Task.checkCancellation()
                let result:MediaIOReceipt
                do {result=try await MediaIOConverter.convertVideo(input,container:container,mode:mode,in:workspace)}
                catch {
                    if error is CancellationError || error is MediaIOStageRetirementFailure {throw error}
                    try check(name=="interrupted","positive control conversion refused")
                    try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==stageBefore,"refused conversion leaked files")
                    let e=error as NSError
                    witnesses.append(["source":name,"mode":label,"result":"refused","domain":e.domain,"code":e.code])
                    continue
                }
                var evidence:[String:Any]
                do {evidence=try await inspect(result.url)}
                catch {try Task.checkCancellation();evidence=["complete":false,"error":error.localizedDescription]}
                try check(result.pendingRetirement==nil,"interruption conversion left pending retirement")
                try check(try result.output.release() == .removed,"interruption result release")
                try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==stageBefore,"interruption result left files")
                let full=evidence["complete"] as? Bool == true
                // The truncated input has no authored late picture. Never let a successful
                // return with only its prefix pass as a complete conversion.
                safe=safe && full
                witnesses.append(["source":name,"mode":label,"result":"returned","decode":evidence,"initial_only_detail":result.detail])
            }
            try input.stage.discardChecked()
            try check(Set(try fm.contentsOfDirectory(atPath:workspace.path))==before,"interruption source left stage")
        }
        try check(try digest(complete)==fullHash && digest(interrupted)==partialHash,"interruption originals changed")
        return ["positive_control":positive,"conversions":witnesses,"no_incomplete_publication":safe,"originals_unchanged":true]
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
