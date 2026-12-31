// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Native compositor qualification with an independently authored moving
/// matte. This deliberately does NOT claim simulator Vision inference quality.
@MainActor
enum DebugSubjectMatteSmoke {
    struct Failure:LocalizedError {
        let detail:String
        var errorDescription:String? {detail}
    }
    private enum Pattern {case foreground,matte,background}
    private static let width=320,height=180,count=60
    private static func x(_ i:Int)->Int {30+i*2}

    private static func writeMovie(_ url:URL,pattern:Pattern) async throws {
        let writer=try AVAssetWriter(outputURL:url,fileType:.mov)
        let input=AVAssetWriterInput(mediaType:.video,outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height
        ])
        input.expectsMediaDataInRealTime=false
        let adaptor=AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String:true
        ])
        guard writer.canAdd(input) else{throw Failure(detail:"Cannot add subject fixture writer.")}
        writer.add(input);guard writer.startWriting() else{throw Failure(detail:"Cannot start subject fixture.")}
        writer.startSession(atSourceTime:.zero)
        var finished=false;defer{if !finished {writer.cancelWriting()}}
        guard let pool=adaptor.pixelBufferPool else{throw Failure(detail:"No subject fixture pool.")}
        for i in 0..<count {
            let deadline=ContinuousClock().now.advanced(by:.seconds(20))
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard ContinuousClock().now<deadline,writer.status == .writing else{throw Failure(detail:"Subject fixture stalled.")}
                try await Task.sleep(for:.milliseconds(5))
            }
            var buffer:CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil,pool,&buffer)==kCVReturnSuccess,let b=buffer,
                  CVPixelBufferLockBaseAddress(b,[])==kCVReturnSuccess else{throw Failure(detail:"Subject fixture buffer unavailable.")}
            let drawn:Bool={
                defer{CVPixelBufferUnlockBaseAddress(b,[])}
                guard let ctx=CGContext(data:CVPixelBufferGetBaseAddress(b),width:width,height:height,bitsPerComponent:8,
                    bytesPerRow:CVPixelBufferGetBytesPerRow(b),space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue|CGImageAlphaInfo.premultipliedFirst.rawValue) else{return false}
                switch pattern {
                case .background:
                    if i<30 {ctx.setFillColor(red:0.03,green:0.10,blue:0.92,alpha:1)}
                    else {ctx.setFillColor(red:0.93,green:0.88,blue:0.02,alpha:1)}
                    ctx.fill(CGRect(x:0,y:0,width:width,height:height))
                case .foreground:
                    ctx.setFillColor(red:0.05,green:0.85,blue:0.08,alpha:1)
                    ctx.fill(CGRect(x:0,y:0,width:width,height:height))
                    ctx.setFillColor(red:0.92,green:0.04,blue:0.09,alpha:1)
                    ctx.fill(CGRect(x:x(i),y:45,width:68,height:90))
                    ctx.fill(CGRect(x:250,y:45,width:50,height:90))
                case .matte:
                    ctx.setFillColor(gray:0,alpha:1);ctx.fill(CGRect(x:0,y:0,width:width,height:height))
                    ctx.setFillColor(gray:1,alpha:1);ctx.fill(CGRect(x:x(i),y:45,width:68,height:90))
                    ctx.setFillColor(gray:0,alpha:1);ctx.fill(CGRect(x:x(i)+24,y:70,width:20,height:40))
                }
                return true
            }()
            guard drawn,adaptor.append(b,withPresentationTime:CMTime(value:Int64(i),timescale:30))
            else{throw Failure(detail:"Subject fixture append failed.")}
        }
        writer.endSession(atSourceTime:CMTime(value:Int64(count),timescale:30));input.markAsFinished()
        await writer.finishWriting();guard writer.status == .completed else{throw Failure(detail:"Subject fixture writer failed.")}
        finished=true
    }

    private static func photo(_ url:URL)throws {
        guard let context=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:width*4,
            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else{throw Failure(detail:"Subject photo fixture unavailable.")}
        context.setFillColor(red:0.03,green:0.1,blue:0.92,alpha:1)
        context.fill(CGRect(x:0,y:0,width:width,height:height))
        guard let image=context.makeImage() else{throw Failure(detail:"Subject photo fixture unavailable.")}
        try png(image,url:url)
    }
    private static func png(_ image:CGImage,url:URL)throws {
        guard let dest=CGImageDestinationCreateWithURL(url as CFURL,UTType.png.identifier as CFString,1,nil)
        else{throw Failure(detail:"Cannot save subject PNG.")}
        CGImageDestinationAddImage(dest,image,nil)
        guard CGImageDestinationFinalize(dest) else{throw Failure(detail:"Cannot finalize subject PNG.")}
    }
    private static func pixel(_ image:CGImage,x:Int,y:Int)throws->[Int] {
        guard let patch=image.cropping(to:CGRect(x:x-2,y:y-2,width:5,height:5)),
              let ctx=CGContext(data:nil,width:5,height:5,bitsPerComponent:8,bytesPerRow:20,space:CGColorSpaceCreateDeviceRGB(),
                         bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue|CGImageAlphaInfo.premultipliedLast.rawValue),
              let data=ctx.data else{throw Failure(detail:"Subject pixel missing.")}
        ctx.draw(patch,in:CGRect(x:0,y:0,width:5,height:5))
        let p=data.assumingMemoryBound(to:UInt8.self)
        return (0..<3).map{c in (0..<25).reduce(0){$0+Int(p[4*$1+c])}/25}
    }
    private static func red(_ p:[Int])->Bool {p[0]>125 && p[0]>max(p[1],p[2])+60}
    private static func blue(_ p:[Int])->Bool {p[2]>125 && p[2]>max(p[0],p[1])+60}
    private static func yellow(_ p:[Int])->Bool {min(p[0],p[1])>120 && min(p[0],p[1])>p[2]+65}

    static func run() async throws->String {
        let fm=FileManager.default,root=fm.temporaryDirectory.appendingPathComponent("SubjectSmoke-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        var imported:[MediaAsset]=[]
        defer {for asset in imported {try? MediaPipeline.discardUncommittedImport(asset)};try? fm.removeItem(at:root)}
        let source=root.appendingPathComponent("foreground.mov"),matteURL=root.appendingPathComponent("matte.mov")
        let movieBG=root.appendingPathComponent("background.mov"),photoBG=root.appendingPathComponent("background.png")
        try await writeMovie(source,pattern:.foreground);try await writeMovie(matteURL,pattern:.matte)
        try await writeMovie(movieBG,pattern:.background);try photo(photoBG)
        let fg=try await MediaPipeline.importFile(source);imported.append(fg)
        var matte=try await MediaPipeline.importFile(matteURL);imported.append(matte);matte.kind = .subjectMatte
        let movie=try await MediaPipeline.importFile(movieBG);imported.append(movie)
        let still=try await MediaPipeline.importFile(photoBG);imported.append(still)
        let original=try Data(contentsOf:MediaPipeline.mediaURL(for:fg))
        // Nonzero trim exercises source mapping independently of mask PTS.
        let clip=Clip(assetID:fg.id,sourceStartTicks:120,sourceDurationTicks:960)
        let seed=try await VideoSubjectMatte.seed(.init(clip:clip,asset:fg))
        guard seed.actual==CMTime(value:120,timescale:600),seed.image.width==width,seed.image.height==height,
              red(try pixel(seed.image,x:x(6)+10,y:90)) else{throw Failure(detail:"Subject reviewed seed did not match the nonzero source anchor.")}
        guard let spec=SubjectMatte(assetID:matte.id,sourceStartTicks:0,sourceDurationTicks:1200),
              matte.durationTicks==1200,fg.durationTicks==1200 else{throw Failure(detail:"Unexpected exact fixture clocks.")}
        for bg in [still,movie] {
            var project=Project(assets:[fg],clips:[clip],canvasWidth:width,canvasHeight:height)
            let before=project
            // The chosen file was not in the project catalog. Admit it and
            // the mask in one edit, never via a preliminary timeline import.
            try project.setSubjectMatte(clipID:clip.id,matte:spec,asset:matte,backgroundID:bg.id,backgroundAsset:bg)
            guard before.assets.count==1,project.assets.count==3,project.clips.count==2 else {
                throw Failure(detail:"Fresh background was not admitted atomically.")
            }
            let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
            guard reopened==project else{throw Failure(detail:"Subject matte did not survive reopen.")}
            let prepared=try await MediaPipeline.prepare(reopened)
            let output=root.appendingPathComponent(bg.kind == .image ? "subject-photo.mp4":"subject-video.mp4")
            try await MediaPipeline.export(prepared,to:output)
            let generator=AVAssetImageGenerator(asset:AVURLAsset(url:output))
            let item=prepared.makePlayerItem(),preview=AVAssetImageGenerator(asset:item.asset)
            preview.videoComposition=item.videoComposition
            for gen in [generator,preview] {gen.requestedTimeToleranceBefore = .zero;gen.requestedTimeToleranceAfter = .zero}
            for t in [0.2,0.8,1.4] {
                let time=CMTime(seconds:t,preferredTimescale:600)
                let decoded=try await generator.image(at:time).image
                let live=try await preview.image(at:time).image
                let i=Int((t+0.2)*30+0.01)
                let inside=x(i)+10,hole=x(i)+34
                let a=try pixel(decoded,x:inside,y:90),b=try pixel(decoded,x:hole,y:90),outside=try pixel(decoded,x:270,y:90)
                let expectedYellow=bg.kind == .video && t>=1
                guard red(a),(expectedYellow ? yellow(b):blue(b)),(expectedYellow ? yellow(outside):blue(outside)),
                      zip(a,try pixel(live,x:inside,y:90)).allSatisfy({abs($0.0-$0.1)<35}),
                      zip(b,try pixel(live,x:hole,y:90)).allSatisfy({abs($0.0-$0.1)<35})
                else{throw Failure(detail:"Subject matte native pixel or clock mismatch at \\(t): \\(a)/\\(b)/\\(outside).")}
                if t==1.4 {
                    let documents=fm.urls(for:.documentDirectory,in:.userDomainMask)[0]
                    try png(decoded,url:documents.appendingPathComponent(bg.kind == .image ? "Angel-subject-photo-background.png":"Angel-subject-video-background.png"))
                }
            }
        }
        guard try Data(contentsOf:MediaPipeline.mediaURL(for:fg))==original else{throw Failure(detail:"Subject source mutated.")}
        return "SUBJECT_MATTE_COMPOSITOR_V1: actual H264 source and independently authored moving grayscale mask with a hole, nonzero trim, fresh background catalog admission, source over photo and changing video, decoded MP4 and preview at three source times, distractor and hole show replacement, original unchanged. Synthetic mask adapter proof only; not Vision model accuracy."
    }
}
#endif
