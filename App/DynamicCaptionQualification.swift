// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Authored local speech timing, not a recognizer/model-accuracy test. Probe
/// final decoded MP4 pixels at independent expected timestamps and aspect
/// ratios; no Photos access, external tracks, or real user data.
@MainActor enum DynamicCaptionQualification {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Dynamic captions: " + detail }
    }
    private struct Accent { let count: Int; let x: Double; let span: Int }
    private static func require(_ value: Bool, _ why: String) throws { if !value { throw Failure(detail: why) } }

    static func run() async throws -> String {
        // The adapter must not floor to the 30fps grid before the scene
        // checks the actual half-open duration. In particular 41...59 must
        // remain outside a 41-tick project, and a negative fraction is invalid.
        for tick in [Int64(39),40,41,59,60] {
            try require(DynamicCaptionPreviewClock.projectTick(CMTime(value:tick,timescale:600)) == tick,
                        "preview clock pre-gridded tick \(tick)")
        }
        try require(DynamicCaptionPreviewClock.projectTick(CMTime(value:-1,timescale:1200)) == -1,
                    "negative fractional preview time")
        try require(DynamicCaptionPreviewClock.projectTick(.invalid) == -1,"invalid preview time")
        let tailAsset = MediaAsset(filename:"preview-clock-only.mov",kind:.video,durationTicks:41,
            captionCues:[CaptionCue(startTicks:40,durationTicks:1,text:"tail")])
        let tail = Project(assets:[tailAsset],clips:[Clip(assetID:tailAsset.id,sourceDurationTicks:41)],
                           canvasWidth:320,canvasHeight:180)
        let tailScene = try DynamicCaptionScene.prepare(plan:DynamicCaptionTimeline.prepare(project:tail),width:320,height:180)
        for tick in [Int64(39),40,41,59,60] {
            let actual = DynamicCaptionPreviewClock.projectTick(CMTime(value:tick,timescale:600))
            try require((try tailScene.overlay(atTick:actual) != nil) == (tick == 40),
                        "partial terminal preview frame \(tick)")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("angel-dynamic-caption-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let source = root.appendingPathComponent("gray.mov")
        try await writeGray(source)
        let imported = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(imported) }
        let originalURL = try MediaPipeline.mediaURL(for:imported)
        let original = try Data(contentsOf:originalURL)
        let clip = Clip(assetID:imported.id,sourceStartTicks:300,sourceDurationTicks:1200)
        guard let scope = DirectorScope(asset:imported,clip:clip) else { throw Failure(detail:"source scope") }
        // Independent expected mapping: [501,699) -> [100,199),
        // [741,861) -> [220,280), [981,1121) -> [462,742).
        let authored: [(Int64,Int64,String)] = [(501,699,"GO"),(741,861,"GO"),(981,1121,"NORTH STAR")]
        let samples = authored.map { a,b,text in
            DirectorSpeechSample(timestamp:Double(a-300)/600,duration:Double(b-a)/600,text:text,recognitionConfidence:nil)
        }
        guard let evidence = DirectorSpeechEvidence(scope:scope,capture:scope.range,samples:samples),
              let fast = VelocityPiece(sourceTicks:600,timelineTicks:300),let slow = VelocityPiece(sourceTicks:600,timelineTicks:1200),
              let velocity = VelocityPlan(pieces:[fast,slow]) else { throw Failure(detail:"authored timing fixture") }
        var asset = imported
        var style = DynamicCaptionStyle(preset:.studio); style.activeColor = .init(255,0,255); style.animation = .none
        asset.captionCues = try evidence.dynamicCues(style:style)
        var edit = clip; edit.velocityPlan = velocity
        var totalFrames=0, peakTextures=0, samplesChecked=0
        let documents = try FileManager.default.url(for:.documentDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        for (width,height) in [(640,360),(360,640),(480,480)] {
            try Task.checkCancellation()
            DebugHighlightSmoke.stage("dynamic captions: \(width)x\(height) decoded MP4")
            let project = Project(assets:[asset],clips:[edit],canvasWidth:width,canvasHeight:height)
            guard let plan = try CaptionBurnPlan.make(project:project,style:.classic),let timeline = plan.dynamic else { throw Failure(detail:"missing render plan") }
            try require(timeline.pages.flatMap(\.groups).map(\.timeline) == [100..<199,220..<280,462..<742],"Velocity group projection")
            let scene = try DynamicCaptionScene.prepare(plan:timeline,width:width,height:height)
            peakTextures=max(peakTextures,scene.retainedTextureBytes)
            let prepared = try await MediaPipeline.prepare(project)
            let clean = root.appendingPathComponent("clean-\(width)x\(height).mp4")
            let movie = root.appendingPathComponent("caption-\(width)x\(height).mp4")
            try await MediaPipeline.export(prepared,to:clean)
            try await MediaPipeline.export(prepared,to:movie,captionPlan:plan)
            totalFrames += try await DebugCaptionBurnSmoke.verifyFrameClock(movie,plan:plan,frameWidth:width,frameHeight:height)
            let cleanGenerator = generator(clean,exact:false), burnGenerator = generator(movie,exact:true)
            var active: [Int64:Accent] = [:]
            var glyphSamples: [Int64:[UInt8]] = [:]
            let probes: [Int64] = [80,100,180,200,220,260,280,460,480,740,760]
            for tick in probes {
                try Task.checkCancellation()
                let a = try await frame(cleanGenerator,tick:tick,width:width,height:height,exact:false)
                let b = try await frame(burnGenerator,tick:tick,width:width,height:height)
                let p = try pixels(a), q = try pixels(b)
                let detected = accent(q,width:width,height:height)
                let expected = [100,180,220,260,480,740].contains(tick)
                try require(expected ? detected.count >= 8 : detected.count == 0,"\(width)x\(height) accent at tick \(tick) count=\(detected.count)")
                try require(accent(p,width:width,height:height).count == 0,"clean control contains accent")
                if expected { active[tick] = detected }
                if [100,200,220,480].contains(tick) { glyphSamples[tick]=q }
                try require(outsideDifference(p,q,width:width,height:height,safe:scene.safeArea)<0.004,"outside safe caption area changes at \(tick)")
                samplesChecked += 1
                if tick == 480 {
                    let path = documents.appendingPathComponent("Angel-dynamic-caption-\(width)x\(height).png")
                    if FileManager.default.fileExists(atPath:path.path) { try FileManager.default.removeItem(at:path) }
                    guard let writer = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString,1,nil) else { throw Failure(detail:"decoded PNG destination") }
                    CGImageDestinationAddImage(writer,b,nil)
                    try require(CGImageDestinationFinalize(writer),"decoded PNG write")
                }
            }
            // The first Build 160 native fixture exposed a completed silent
            // intermediate with 74/75 exact frames. Check the actual final
            // captioned frame against a separately requested exact picture
            // from the original prepared graph, not the preceding MP4 frame.
            let item = prepared.makePlayerItem()
            let sourceGenerator = AVAssetImageGenerator(asset:item.asset)
            sourceGenerator.videoComposition = item.videoComposition
            sourceGenerator.requestedTimeToleranceBefore = .zero
            sourceGenerator.requestedTimeToleranceAfter = .zero
            let terminal = try await frame(sourceGenerator,tick:1480,width:width,height:height)
            let decodedTerminal = try await frame(burnGenerator,tick:1480,width:width,height:height)
            let terminalPixels = try pixels(terminal), finalPixels = try pixels(decodedTerminal)
            try require(accent(finalPixels,width:width,height:height).count == 0,"terminal picture has unexpected caption")
            try require(outsideDifference(terminalPixels,finalPixels,width:width,height:height,safe:.null) < 0.01,
                        "terminal picture differs from exact original composition")
            samplesChecked += 1
            guard let first=active[100],let second=active[220],let phrase=active[480] else { throw Failure(detail:"missing probes") }
            // Identically spelled groups must illuminate different glyph
            // runs. Both words in the final group have one true interval.
            try require(first.x+3<second.x && second.x+3<phrase.x && phrase.span>first.span*2,"stable repeat/group pixels \(first.x), \(second.x), \(phrase.x); spans \(first.span),\(phrase.span)")
            guard let neutral = glyphSamples[200] else { throw Failure(detail:"neutral glyph reference") }
            for tick in [Int64(100),220,480] {
                guard let image = glyphSamples[tick] else { throw Failure(detail:"active glyph reference") }
                try require(glyphOverlap(image,neutral:neutral) >= 0.25,"accent is misaligned with neutral glyphs at \(tick)")
            }
            try require(prepared.makePlayerItem().videoComposition?.animationTool == nil,"clean player graph mutated")
            if width == 640 && height == 360 {
                let canceledURL = root.appendingPathComponent("canceled.mp4")
                let canceled = Task { try await MediaPipeline.export(prepared,to:canceledURL,captionPlan:plan) }
                canceled.cancel()
                do { try await canceled.value; throw Failure(detail:"canceled native export succeeded") }
                catch is CancellationError {}
                try require(!FileManager.default.fileExists(atPath:canceledURL.path),"canceled export published output")
            }
            // Same sampler as viewport; actual MP4 pixels were tested above.
            let before = try scene.overlay(atTick:80), during = try scene.overlay(atTick:100), after = try scene.overlay(atTick:760)
            try require(before == nil && during != nil && after == nil,"shared preview overlay membership")
            let final = documents.appendingPathComponent("Angel-dynamic-caption-\(width)x\(height).mp4")
            if FileManager.default.fileExists(atPath:final.path) { try FileManager.default.removeItem(at:final) }
            try FileManager.default.copyItem(at:movie,to:final)
        }
        // Four style preparations, exact group IDs and unchanged timing. A
        // prepared texture budget is reported, not physical-device RSS.
        for preset in DynamicCaptionPreset.allCases {
            var variant = asset
            variant.captionCues = try evidence.dynamicCues(style:.init(preset:preset))
            let p = Project(assets:[variant],clips:[edit],canvasWidth:640,canvasHeight:360)
            let plan = try DynamicCaptionTimeline.prepare(project:p)
            let scene = try DynamicCaptionScene.prepare(plan:plan,width:640,height:360)
            peakTextures=max(peakTextures,scene.retainedTextureBytes)
            try require(try scene.overlay(atTick:100,reduceMotion:true) != nil,"preset \(preset.rawValue) reduced motion")
        }
        DebugHighlightSmoke.stage("dynamic captions: native transcript admission and international layout")
        let sessionChecks = try await verifyTranscriptAdmission(asset:asset,clip:edit,source:source)
        let layoutChecks = try verifyInternationalLayout(asset:asset,clip:edit)
        try require(try Data(contentsOf:originalURL)==original,"original media changed")
        return "DYNAMIC_CAPTIONS_V2: native decoded 3 aspect-ratio MP4s, \(totalFrames) exact 30fps frames, \(samplesChecked) color/safe-area and exact terminal picture probes; repeated GO distinguished and NORTH STAR group active together after Velocity; 4 prepared presets, canceled export left no output, clean player intact, maximum retained texture bytes \(peakTextures); \(sessionChecks) native transcript admission/history probes and \(layoutChecks) international layout probes; synthetic ASR times, not physical device/actual recognition or mounted UI."
    }

    /// Exercise the actual native transcript session against an imported file,
    /// not just pure Project equality. The host still owns mounting and save.
    private static func verifyTranscriptAdmission(asset:MediaAsset,clip:Clip,source:URL) async throws -> Int {
        let base = Project(assets:[asset],clips:[clip],canvasWidth:640,canvasHeight:360)
        let epoch = UUID()
        let session = try DynamicTranscriptSession(project:base,selectedClip:clip.id,workspaceEpoch:epoch)
        var checks = 0
        func refuses(_ why:String,_ work:() throws -> Void) throws {
            do { try work(); throw Failure(detail:why) }
            catch DynamicCaptionEditError.stale { checks += 1 }
        }
        try refuses("unchanged session generated an Apply request") { _ = try session.request(revision:session.draft.revision) }
        guard let cue = session.draft.cues.first, let group = cue.dynamic?.groups.first else { throw Failure(detail:"native transcript group") }
        let revision = session.draft.revision
        try require(session.edit(revision:revision) {
            try $0.correct(cueID:cue.id,groupID:group.id,text:"GO NOW",start:group.startTicks,end:group.endTicks,expectedRevision:revision)
        },"native correction refused")
        let request = try session.request(revision:session.draft.revision)
        try session.validate(request,current:base,workspaceEpoch:epoch)
        guard let corrected = request.candidate.assets[0].captionCues?.first?.dynamic?.groups.first else { throw Failure(detail:"corrected native group") }
        try require(corrected.id == group.id && corrected.text == "GO NOW" && corrected.observation == group.observation && corrected.textEdited && !corrected.timingEdited,"native correction changed evidence or timing")
        checks += 1
        let plan = try DynamicCaptionTimeline.prepare(project:request.candidate)
        _ = try await DynamicCaptionScene.prepareAsync(plan:plan,width:640,height:360)
        try session.validate(request,current:base,workspaceEpoch:epoch)
        checks += 1
        try refuses("changed workspace accepted a native request") { try session.validate(request,current:base,workspaceEpoch:UUID()) }
        var different = base; different.canvasWidth = 642
        let changedProject = different
        try refuses("changed project accepted a native request") { try session.validate(request,current:changedProject,workspaceEpoch:epoch) }
        var history = try ProjectHistory(base)
        try history.edit { $0 = request.candidate }
        history.undo()
        try require(history.current == base && !history.canUndo && history.canRedo,"one native transcript Undo")
        history.redo()
        try require(history.current == request.candidate && !history.canRedo,"native transcript Redo")
        checks += 2
        let beforeStale = session.draft
        var staleExecuted = false
        let staleAccepted = session.edit(revision:revision) { _ in staleExecuted = true }
        try require(!staleAccepted && !staleExecuted && session.draft == beforeStale,"stale native correction executed or mutated draft")
        checks += 1
        let styleRevision = session.draft.revision
        try require(session.edit(revision:styleRevision) {
            try $0.setStyle(.init(preset:.editorial),expectedRevision:styleRevision)
        },"native style correction refused")
        try refuses("old native Apply survived a style revision") { try session.validate(request,current:base,workspaceEpoch:epoch) }
        let latest = try session.request(revision:session.draft.revision)
        try session.validate(latest,current:base,workspaceEpoch:epoch)
        session.cancel()
        try refuses("closed native session accepted an Apply") { try session.validate(latest,current:base,workspaceEpoch:epoch) }
        // Change only a SECOND disposable synthetic import, never the source
        // used by the decoded MP4 witness, then confirm the live file key is
        // checked again before the host may persist the old request.
        let disposable = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(disposable) }
        let otherClip = Clip(assetID:disposable.id,sourceDurationTicks:600)
        let otherProject = Project(assets:[disposable],clips:[otherClip],canvasWidth:640,canvasHeight:360)
        let other = try DynamicTranscriptSession(project:otherProject,selectedClip:otherClip.id,workspaceEpoch:epoch)
        let otherRevision = other.draft.revision
        try require(other.edit(revision:otherRevision) {
            try $0.addManual(text:"OWNED",start:0,end:200,expectedRevision:otherRevision)
        },"disposable native correction refused")
        let old = try other.request(revision:other.draft.revision)
        try other.validate(old,current:otherProject,workspaceEpoch:epoch)
        let url = try MediaPipeline.mediaURL(for:disposable)
        let handle = try FileHandle(forWritingTo:url)
        do {
            try handle.seekToEnd(); try handle.write(contentsOf:Data([0])); try handle.close()
        } catch { try? handle.close(); throw error }
        try refuses("changed native source accepted an old request") { try other.validate(old,current:otherProject,workspaceEpoch:epoch) }
        other.cancel()
        return checks
    }

    /// A single multiword non-Latin timed group must wrap as text, not
    /// gain fabricated word timestamps. Qualify actual Core Text ink and
    /// canvas placement independently from the existing ASCII MP4 fixture.
    private static func verifyInternationalLayout(asset:MediaAsset,clip:Clip) throws -> Int {
        let group = DynamicCaptionGroup(text:"СЕВЕРНАЯ ЗВЕЗДА",startTicks:501,endTicks:699,origin:.manual)
        var style = DynamicCaptionStyle(preset:.studio)
        style.activeColor = .init(255,0,255); style.animation = .none
        style.lineCharacterLimit = 12; style.maximumLines = 2
        func project(_ style:DynamicCaptionStyle,width:Int,height:Int,group:DynamicCaptionGroup) -> Project {
            var copy = asset
            let payload = DynamicCaptionPayload(groups:[group],style:style)
            copy.captionCues = [CaptionCue(startTicks:501,durationTicks:198,text:payload.displayText,dynamic:payload)]
            return Project(assets:[copy],clips:[clip],canvasWidth:width,canvasHeight:height)
        }
        let context = CIContext(options:[.cacheIntermediates:false])
        func colorRows(_ raster:CGImage) throws -> [Int] {
            let bytes = try pixels(raster)
            var rows = [Int](repeating:0,count:raster.height)
            for y in 0..<raster.height { for x in 0..<raster.width {
                let index = (y*raster.width+x)*4
                let r = Int(bytes[index]), g = Int(bytes[index+1]), b = Int(bytes[index+2])
                if min(r,b)>120 && min(r,b)-g>38 { rows[y] += 1 }
            } }
            return rows
        }
        let short = DynamicCaptionGroup(text:"СЕВЕРНАЯ",startTicks:501,endTicks:699,origin:.manual)
        var checks = 0
        for (width,height) in [(640,360),(360,640),(480,480)] {
            try Task.checkCancellation()
            let plan = try DynamicCaptionTimeline.prepare(project:project(style,width:width,height:height,group:group))
            try require(plan.pages.flatMap(\.groups).count == 1 && plan.pages.flatMap(\.groups).first?.timeline == (100..<199),"international text invented timing")
            let scene = try DynamicCaptionScene.prepare(plan:plan,width:width,height:height)
            guard let overlay = try scene.overlay(atTick:100), scene.safeArea.contains(overlay.extent),
                  let raster = context.createCGImage(overlay,from:overlay.extent) else { throw Failure(detail:"international safe raster") }
            let rows = try colorRows(raster)
            let controlPlan = try DynamicCaptionTimeline.prepare(project:project(style,width:width,height:height,group:short))
            let controlScene = try DynamicCaptionScene.prepare(plan:controlPlan,width:width,height:height)
            guard let single = try controlScene.overlay(atTick:100), let singleRaster = context.createCGImage(single,from:single.extent) else { throw Failure(detail:"international single-line control") }
            let control = try colorRows(singleRaster)
            guard let top = rows.firstIndex(where:{ $0>0 }), let bottom = rows.lastIndex(where:{ $0>0 }), top<bottom,
                  let controlTop = control.firstIndex(where:{ $0>0 }), let controlBottom = control.lastIndex(where:{ $0>0 }), controlTop<controlBottom else { throw Failure(detail:"international active glyphs absent") }
            let middle = (top+bottom)/2
            try require(Double(bottom-top)>1.4*Double(controlBottom-controlTop) && rows[top...middle].reduce(0,+)>=8 && rows[(middle+1)...bottom].reduce(0,+)>=8,"international wrap lacks two active rows versus single-line control")
            let before = try scene.overlay(atTick:80), after = try scene.overlay(atTick:200)
            try require(before==nil && after==nil,"international group leaked outside authored range")
            checks += 1
            var impossible=style; impossible.maximumLines=1
            let invalid = try DynamicCaptionTimeline.prepare(project:project(impossible,width:width,height:height,group:group))
            do {
                _ = try DynamicCaptionScene.prepare(plan:invalid,width:width,height:height)
            } catch DynamicCaptionRenderIssue.layout { checks += 1; continue }
            throw Failure(detail:"international line limit silently dropped text")
        }
        return checks
    }

    private static func writeGray(_ url: URL) async throws {
        let writer = try AVAssetWriter(outputURL:url,fileType:.mov)
        let width=320,height=180
        let input = AVAssetWriterInput(mediaType:.video,outputSettings:[AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:width,AVVideoHeightKey:height])
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,sourcePixelBufferAttributes:[
            kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,kCVPixelBufferWidthKey as String:width,kCVPixelBufferHeightKey as String:height])
        guard writer.canAdd(input) else { throw Failure(detail:"gray fixture writer input") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure(detail:"gray fixture writer start") }
        writer.startSession(atSourceTime:.zero)
        var done=false
        defer { if !done { writer.cancelWriting() } }
        for i in 0..<90 {
            try Task.checkCancellation()
            for _ in 0..<300 where !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds:5_000_000) }
            guard input.isReadyForMoreMediaData,let pool=adapter.pixelBufferPool else { throw Failure(detail:"gray fixture writer stalled") }
            var optional:CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&optional)==kCVReturnSuccess,let buffer=optional else { throw Failure(detail:"gray fixture buffer") }
            CVPixelBufferLockBaseAddress(buffer,[])
            if let bytes=CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to:UInt8.self) {
                let stride=CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<height { for x in 0..<width {
                    let offset=y*stride+x*4, v=UInt8(76+((x/32+y/32+i/10)%3)*12)
                    bytes[offset]=v; bytes[offset+1]=v; bytes[offset+2]=v; bytes[offset+3]=255
                } }
            }
            CVPixelBufferUnlockBaseAddress(buffer,[])
            guard adapter.append(buffer,withPresentationTime:CMTime(value:Int64(i),timescale:30)) else { throw writer.error ?? Failure(detail:"gray fixture append") }
        }
        writer.endSession(atSourceTime:CMTime(value:3,timescale:1)); input.markAsFinished(); await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure(detail:"gray fixture finish") }
        done=true
    }

    private static func generator(_ url:URL,exact:Bool)->AVAssetImageGenerator {
        let g=AVAssetImageGenerator(asset:AVURLAsset(url:url,options:[AVURLAssetPreferPreciseDurationAndTimingKey:true]))
        g.appliesPreferredTrackTransform=true
        let tolerance = exact ? CMTime.zero : CMTime(value:20,timescale:Project.timescale)
        g.requestedTimeToleranceBefore = tolerance; g.requestedTimeToleranceAfter = tolerance
        return g
    }
    private static func frame(_ g:AVAssetImageGenerator,tick:Int64,width:Int,height:Int,exact:Bool=true) async throws -> CGImage {
        try Task.checkCancellation()
        let time=CMTime(value:tick,timescale:Project.timescale)
        let result=try await g.image(at:time)
        guard result.actualTime.isNumeric,
              exact ? CMTimeCompare(result.actualTime,time)==0 : abs(result.actualTime.seconds-time.seconds)<=1.0/30.0+0.001,
              result.image.width==width,result.image.height==height else { throw Failure(detail:"decoded PTS or dimensions") }
        return result.image
    }
    private static func pixels(_ image:CGImage) throws -> [UInt8] {
        var data=[UInt8](repeating:0,count:image.width*image.height*4)
        let ok=data.withUnsafeMutableBytes { raw -> Bool in
            guard let c=CGContext(data:raw.baseAddress,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue|CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            c.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height)); return true
        }
        guard ok else { throw Failure(detail:"decoded pixel buffer") }; return data
    }
    private static func accent(_ bytes:[UInt8],width:Int,height:Int)->Accent {
        var count=0,xsum=0,left=width,right=0
        for y in 0..<height { for x in 0..<width {
            let i=(y*width+x)*4,r=Int(bytes[i]),g=Int(bytes[i+1]),b=Int(bytes[i+2])
            if min(r,b)>120 && min(r,b)-g>38 { count+=1; xsum+=x; left=min(left,x); right=max(right,x) }
        } }
        return Accent(count:count,x:count==0 ? 0:Double(xsum)/Double(count),span:count==0 ? 0:right-left+1)
    }
    private static func glyphOverlap(_ active:[UInt8],neutral:[UInt8])->Double {
        var colored=0,overlap=0
        for i in stride(from:0,to:active.count,by:4) {
            let r=Int(active[i]),g=Int(active[i+1]),b=Int(active[i+2])
            if min(r,b)>120 && min(r,b)-g>38 {
                colored+=1
                if min(neutral[i],neutral[i+1],neutral[i+2])>145 { overlap+=1 }
            }
        }
        return colored==0 ? 0:Double(overlap)/Double(colored)
    }
    private static func outsideDifference(_ a:[UInt8],_ b:[UInt8],width:Int,height:Int,safe:CGRect)->Double {
        var tested=0,changed=0
        for y in 0..<height { for x in 0..<width where !safe.insetBy(dx:-4,dy:-4).contains(CGPoint(x:x,y:height-y-1)) {
            let i=(y*width+x)*4; tested+=1
            if max(abs(Int(a[i])-Int(b[i])),abs(Int(a[i+1])-Int(b[i+1])),abs(Int(a[i+2])-Int(b[i+2])))>32 { changed+=1 }
        } }
        return tested==0 ? 1:Double(changed)/Double(tested)
    }
}
#endif
