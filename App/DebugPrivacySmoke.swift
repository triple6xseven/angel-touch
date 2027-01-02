#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import UIKit
import ImageIO
import UniformTypeIdentifiers
import EditingCore

@MainActor
enum DebugPrivacySmoke {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static let w = 320, h = 180, fps = 24, frames = 48

    /// A textured, slowly moving synthetic object and a blue background.
    /// No actual person or identifying number is included in the test.
    private static func longTargetX(_ frame: Int) -> Int {
        let phase=frame % 64
        return 40 + min(phase,64-phase)
    }

    static func writeFixture(_ url: URL, showUntil: Int? = nil,
                             frameCount: Int = 48, boundedMotion: Bool = false) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ])
        guard writer.canAdd(input) else { throw Failure(detail: "Cannot create privacy source.") }
        writer.add(input)
        guard writer.startWriting() else { throw Failure(detail: "Cannot start privacy fixture.") }
        writer.startSession(atSourceTime: .zero)
        var finished = false
        defer { if !finished, writer.status == .writing { writer.cancelWriting() } }
        guard let pool = adaptor.pixelBufferPool else { throw Failure(detail: "No fixture buffer pool.") }
        for i in 0..<frameCount {
            let deadline = Date().addingTimeInterval(30)
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard Date() < deadline, writer.status == .writing else { throw Failure(detail: "Privacy source writer stalled.") }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let b = buffer,
                  CVPixelBufferLockBaseAddress(b, []) == kCVReturnSuccess else { throw Failure(detail: "Fixture buffer failed.") }
            let drawn: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(b, []) }
                guard let context = CGContext(data: CVPixelBufferGetBaseAddress(b), width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue |
                    CGImageAlphaInfo.premultipliedFirst.rawValue) else { return false }
                context.setFillColor(red: 0.12, green: 0.20, blue: 0.72, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: w, height: h))
                if let showUntil, i >= showUntil { return true }
                let x = boundedMotion ? longTargetX(i) : 40 + i
                for row in 0..<6 {
                    for col in 0..<8 {
                        let light = (row + col).isMultiple(of: 2)
                        let shade: CGFloat = light ? 0.94 : 0.08
                        context.setFillColor(red: shade, green: shade, blue: shade, alpha: 1)
                        context.fill(CGRect(x: x + col * 8, y: 66 + row * 8, width: 8, height: 8))
                    }
                }
                // Asymmetry helps a generic object tracker locate the target.
                context.setFillColor(red: 1, green: 0.10, blue: 0.16, alpha: 1)
                context.fill(CGRect(x: x, y: 102, width: 12, height: 12))
                return true
            }()
            guard drawn, adaptor.append(b, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                throw Failure(detail: "Cannot append privacy fixture.")
            }
        }
        writer.endSession(atSourceTime: CMTime(value: Int64(frameCount), timescale: Int32(fps)))
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw Failure(detail: "Privacy fixture writer failed.") }
        finished = true
    }

    private static func frame(_ asset: AVAsset, time: Double, composition: AVVideoComposition? = nil) async throws -> CGImage {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.videoComposition = composition
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try await gen.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let p = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Failure(detail: "Cannot inspect privacy pixels.") }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return withExtendedLifetime(ctx) { [Int(p[0]), Int(p[1]), Int(p[2])] }
    }

    private static func png(_ image: CGImage, _ name: String) throws {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure(detail: "Could not write privacy proof PNG.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(detail: "Could not finalize privacy proof PNG.") }
    }

    /// Synthetic OCR controls only; no real registration or personal data.
    private static func plateFixture(includePlate:Bool) throws -> CGImage {
        let size=CGSize(width:960,height:540),format=UIGraphicsImageRendererFormat()
        format.scale=1;format.opaque=true;format.preferredRange = .standard
        let image=UIGraphicsImageRenderer(size:size,format:format).image { context in
            context.cgContext.setFillColor(UIColor(red:0.12,green:0.20,blue:0.72,alpha:1).cgColor)
            context.cgContext.fill(CGRect(origin:.zero,size:size))
            func label(_ value:String,at box:CGRect) {
                context.cgContext.setFillColor(UIColor.white.cgColor);context.cgContext.fill(box)
                let text=NSAttributedString(string:value,attributes:[
                    .font:UIFont.monospacedSystemFont(ofSize:50,weight:.bold),.foregroundColor:UIColor.black
                ])
                let d=text.size()
                text.draw(at:CGPoint(x:box.midX-d.width/2,y:box.midY-d.height/2))
            }
            label("EXIT",at:CGRect(x:70,y:45,width:250,height:90))
            label("12345678",at:CGRect(x:535,y:405,width:350,height:90))
            if includePlate {label("ZX9274",at:CGRect(x:310,y:220,width:340,height:100))}
        }
        guard let cg=image.cgImage else{throw Failure(detail:"Could not create OCR fixture.")}
        return cg
    }

    private static func qualifyPlateOCR() async throws -> String {
        let positive=try plateFixture(includePlate:true),negative=try plateFixture(includePlate:false)
        let result=try await PrivacyPlateOCR.scan(positive,orientation:.up)
        let rejected=try await PrivacyPlateOCR.scan(negative,orientation:.up)
        guard rejected.recognizedCount>=2,rejected.proposals.isEmpty,
              result.recognizedCount>=3,result.proposals.count==1,let region=result.proposals.first?.region,
              region.x<0.5,region.x+region.width>0.5,region.y<0.5,region.y+region.height>0.5
        else{throw Failure(detail:"Local OCR did not recognize both negative controls and isolate the synthetic mixed-text region.")}
        let context=CIContext(options:[.cacheIntermediates:false])
        let rotated=CIImage(cgImage:positive).oriented(.left)
        guard let raw=context.createCGImage(rotated,from:rotated.extent) else{throw Failure(detail:"Rotated OCR fixture unavailable.")}
        let rotatedScan=try await PrivacyPlateOCR.scan(raw,orientation:.right)
        guard rotatedScan.proposals.count==1,let rawRegion=rotatedScan.proposals.first?.region,
              let expected=PrivacyPlateOrientation.right.rawRegion(region),
              abs(rawRegion.x-expected.x)<0.035,abs(rawRegion.y-expected.y)<0.035,
              abs(rawRegion.width-expected.width)<0.05,abs(rawRegion.height-expected.height)<0.05
        else{throw Failure(detail:"Rotated OCR proposal did not map back to raw-source geometry.")}
        let input=CIImage(cgImage:positive)
        let output=try PrivacyFilter.apply(input,region:region,style:.cover)
        guard let covered=context.createCGImage(output,from:input.extent) else{throw Failure(detail:"OCR mask output unavailable.")}
        let x=Int((region.x+region.width*0.1)*Double(positive.width)),y=Int((region.y+region.height*0.15)*Double(positive.height))
        let before=try pixel(positive,x:x,y:y),after=try pixel(covered,x:x,y:y)
        guard (before.max() ?? 0)>80,after.allSatisfy({$0<12}),
              try pixel(positive,x:20,y:20)==pixel(covered,x:20,y:20) else {
            throw Failure(detail:"Explicit opaque cover did not preserve the outside control or cover proposed glyph region.")
        }
        // The direct drawing path must cover the chosen raw image
        // geometry independent of gesture direction, without touching
        // an outside control. This uses the production raster, not
        // a claim that simulator gestures were automated.
        guard let drawn=PrivacyRegionDrawing.region(startX:0.72,startY:0.64,endX:0.29,endY:0.38) else {
            throw Failure(detail:"Direct privacy region geometry refused.")
        }
        let drawnOutput=try PrivacyFilter.apply(input,region:drawn,style:.cover)
        guard let drawnImage=context.createCGImage(drawnOutput,from:input.extent),
              try pixel(drawnImage,x:480,y:260).allSatisfy({$0<12}),
              try pixel(drawnImage,x:20,y:20)==pixel(positive,x:20,y:20) else {
            throw Failure(detail:"Direct region did not cover the raw target.")
        }
        try png(drawnImage,"Angel-privacy-drawn-cover.png")
        try png(positive,"Angel-privacy-plate-source.png")
        try png(covered,"Angel-privacy-plate-cover.png")
        return "PLATE_OCR_PROPOSALS_V1: actual local Vision OCR readable synthetic positive and two readable negative controls; one candidate, raw cardinal mapping after rotation, opaque preview pixels and unchanged outside control. No real plate detection accuracy or anonymity claim. PRIVACY_DRAW_REGION_V1: reverse-direction raw-source geometry, decoded opaque cover and unchanged outside control."
    }

    private static func qualifyLongTrack(_ root: URL) async throws -> String {
        let source=root.appendingPathComponent("privacy-long.mov")
        let seconds=32
        try await writeFixture(source,frameCount:seconds*fps,boundedMotion:true)
        let asset=try await MediaPipeline.importFile(source)
        defer {try? MediaPipeline.discardUncommittedImport(asset)}
        let rawURL=try MediaPipeline.mediaURL(for:asset)
        let original=try Data(contentsOf:rawURL)
        let clip=Clip(assetID:asset.id,sourceDurationTicks:asset.durationTicks)
        let anchorOffset=Int64(16*Project.timescale)
        let request=PrivacyMaskRequest(clip:clip,asset:asset)
        let reviewed=try await PrivacyTracker.sampleFrame(request,offset:anchorOffset)
        guard asset.durationTicks>30*Int64(Project.timescale),let actual=reviewed.actual,
              let seed=UnitRegion(x:Double(longTargetX(16*fps)-2)/320,y:64.0/180,width:68.0/320,height:52.0/180)
        else {throw Failure(detail:"Long privacy fixture or anchor invalid.")}
        let samples=try await PrivacyTracker.track(request,initial:seed,anchorOffset:anchorOffset,reviewedTime:actual)
        guard let mask=PrivacyMask(style:.cover,region:seed,samples:samples),
              samples.first?.tick==0,samples.last?.tick==asset.durationTicks,
              samples.count>180,mask.covers(start:0,end:asset.durationTicks,assetEnd:asset.durationTicks)
        else {throw Failure(detail:"Long track did not cover the full source.")}
        var project=Project(assets:[asset],clips:[clip],canvasWidth:320,canvasHeight:180)
        try project.setPrivacyMask(clipID:clip.id,mask:mask)
        let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
        guard reopened==project else {throw Failure(detail:"Long privacy track failed reopen.")}
        let prepared=try await MediaPipeline.prepare(reopened)
        let url=root.appendingPathComponent("privacy-long-cover.mp4")
        try await MediaPipeline.export(prepared,to:url)
        let output=AVURLAsset(url:url)
        for t in [0.5,15.5,16.0,30.5,31.5] {
            let decoded=try await frame(output,time:t)
            let x=longTargetX(Int(t*Double(fps)))+32
            guard try pixel(decoded,x:x,y:90).allSatisfy({$0<25}),
                  try pixel(decoded,x:250,y:90)[2]>100 else {
                throw Failure(detail:"Long tracked cover exposed selected target or affected control at \(t).")
            }
            if t==31.5 {try png(decoded,"Angel-privacy-long-tail.png")}
        }
        guard try Data(contentsOf:rawURL)==original else {throw Failure(detail:"Long privacy edit mutated source.")}
        return "LONG_PRIVACY_TRACK_V1: actual 32-second source, \(samples.count) Vision observations from reviewed middle anchor, exact full coverage/reopen, real exported opaque pixels including after 30 seconds; original unchanged. Synthetic fixture, not real-world anonymity."
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PrivacySmoke-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("privacy-fixture.mov")
        try await writeFixture(source)
        let original = try Data(contentsOf: source)
        let asset = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        let base = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        guard let seed = UnitRegion(x: 38.0/320, y: 64.0/180, width: 68.0/320, height: 52.0/180),
              let fullRegion = UnitRegion(x: 0.10, y: 0.25, width: 0.45, height: 0.50)
        else { throw Failure(detail: "Invalid fixture region.") }
        let rawURL = try MediaPipeline.mediaURL(for: asset)
        let raw = try await frame(AVURLAsset(url: rawURL), time: 0.5)
        // Measure several neighboring checker centres, not an arbitrary
        // pixel that could fall on a mosaic block boundary.
        let points = (0..<4).flatMap { row in (0..<6).map { col in (56 + col * 8, 78 + row * 8) } }
        func detail(_ image: CGImage) throws -> Double {
            var sum = 0
            for (x, y) in points {
                sum += abs(try pixel(image, x: x, y: y)[0] - pixel(image, x: x + 8, y: y)[0])
            }
            return Double(sum) / Double(points.count)
        }
        let baseDetail = try detail(raw)
        guard baseDetail > 85 else { throw Failure(detail: "Fixture lacks a measurable textured target.") }

        // The separate original-source photo workflow intentionally retains
        // raw pixels, but neither a saved nor cached PNG may lose its warning.
        guard let sourceMask = PrivacyMask(style: .blur, region: fullRegion) else {
            throw Failure(detail: "Invalid source-frame mask.")
        }
        var maskedSource = base
        try maskedSource.setPrivacyMask(clipID: clip.id, mask: sourceMask)
        guard !StudioRequest.timelineSource(clip, url: rawURL, frameTime: 0.5).omitsTimelinePrivacyMask else {
            throw Failure(detail: "Unmasked source received a warning.")
        }
        let sourceFrame = try await StudioSession.qualifySourceFramePrivacy(
            .timelineSource(maskedSource.clips[0], url: rawURL, frameTime: 0.5))
        guard sourceFrame.width == raw.width, sourceFrame.height == raw.height,
              try detail(sourceFrame) > baseDetail * 0.8 else {
            throw Failure(detail: "Original-frame export unexpectedly removed the raw detail.")
        }
        try png(sourceFrame, "Angel-privacy-source-frame.png")

        // Real MP4 and preview use the same custom compositor. Compare
        // inside texture and outside negative control, not just flags.
        for style in [PrivacyMask.Style.blur, .pixelate] {
            var project = base
            guard let mask = PrivacyMask(style: style, region: fullRegion) else { throw Failure(detail: "Bad mask.") }
            try project.setPrivacyMask(clipID: clip.id, mask: mask)
            let prepared = try await MediaPipeline.prepare(project)
            let url = root.appendingPathComponent(style.rawValue + ".mp4")
            try await MediaPipeline.export(prepared, to: url)
            let native = try await frame(AVURLAsset(url: url), time: 0.5)
            let player = prepared.makePlayerItem()
            let preview = try await frame(player.asset, time: 0.5, composition: player.videoComposition)
            let maskedDetail = try detail(native), previewDetail = try detail(preview)
            let outside = try pixel(native, x: 250, y: 90)
            let outsideRaw = try pixel(raw, x: 250, y: 90)
            guard maskedDetail < baseDetail * 0.6, abs(maskedDetail - previewDetail) < 25,
                  zip(outside, outsideRaw).allSatisfy({ abs($0.0 - $0.1) < 30 }) else {
                throw Failure(detail: "\(style.rawValue) did not obscure the texture or affected outside region: baseline \(baseDetail), masked \(maskedDetail), preview \(previewDetail).")
            }
            if style == .blur { try png(raw, "Angel-privacy-before.png"); try png(native, "Angel-privacy-blur.png") }
        }

        // Actual Vision tracking of the generated target; no fabricated
        // observations. Verify coverage of independently known target centers.
        let samples = try await PrivacyTracker.track(PrivacyMaskRequest(clip: clip, asset: asset), initial: seed)
        guard let track = PrivacyMask(style: .cover, region: seed, samples: samples) else { throw Failure(detail: "Track malformed.") }
        for time in [0.5, 1.5] {
            let centerX = Double(40 + Int(time * Double(fps)) + 32) / 320
            guard let r = track.region(at: time * Double(Project.timescale)),
                  centerX >= r.x, centerX <= r.x + r.width, 0.5 >= r.y, 0.5 <= r.y + r.height else {
                throw Failure(detail: "Tracker did not cover known target center at \(time)s.")
            }
        }
        var edited = base
        try edited.setPrivacyMask(clipID: clip.id, mask: track)
        try edited.split(clipID: clip.id, atTimelineTick: 600)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(edited))
        guard reopened == edited else { throw Failure(detail: "Privacy mask did not survive reopen.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let url = root.appendingPathComponent("tracked-cover.mp4")
        try await MediaPipeline.export(prepared, to: url)
        let output = AVURLAsset(url: url)
        for time in [0.5, 1.5] {
            let decoded = try await frame(output, time: time)
            let centerX = 40 + Int(time * Double(fps)) + 32
            let inside = try pixel(decoded, x: centerX, y: 90)
            guard inside.allSatisfy({ $0 < 25 }), try pixel(decoded, x: 250, y: 90)[2] > 100 else {
                throw Failure(detail: "Decoded tracked cover exposed selected target or covered outside control.")
            }
            if time == 1.5 { try png(decoded, "Angel-privacy-tracked-cover.png") }
        }
        // Select the moving object's region on a reviewed middle frame,
        // not at clip start. Both directions must independently cover the
        // known moving target and survive the actual MP4 render.
        let request=PrivacyMaskRequest(clip:clip,asset:asset)
        let middle=try await PrivacyTracker.sampleFrame(request,offset:600,maximumDimension:1024)
        guard let actual=middle.actual,
              let midSeed=UnitRegion(x:62.0/320,y:64.0/180,width:68.0/320,height:52.0/180) else {
            throw Failure(detail:"Middle-frame privacy seed unavailable.")
        }
        let middleSamples=try await PrivacyTracker.track(request,initial:midSeed,anchorOffset:600,reviewedTime:actual)
        guard let middleTrack=PrivacyMask(style:.cover,region:midSeed,samples:middleSamples),
              middleSamples.contains(where:{$0.tick==600 && $0.region==midSeed}),
              middleTrack.covers(start:0,end:clip.sourceDurationTicks,assetEnd:asset.durationTicks)
        else {throw Failure(detail:"Middle-anchor tracking was partial or altered the reviewed seed.")}
        var midProject=base
        try midProject.setPrivacyMask(clipID:clip.id,mask:middleTrack)
        let midPrepared=try await MediaPipeline.prepare(midProject)
        let midURL=root.appendingPathComponent("tracked-middle.mp4")
        try await MediaPipeline.export(midPrepared,to:midURL)
        let midOutput=AVURLAsset(url:midURL)
        for (i,time) in [0.125,1.0,1.75].enumerated() {
            let centerX=40+Int(time*Double(fps))+32
            let decoded=try await frame(midOutput,time:time)
            guard try pixel(decoded,x:centerX,y:90).allSatisfy({$0<25}),
                  try pixel(decoded,x:250,y:90)[2]>100 else {
                throw Failure(detail:"Middle-anchor mask did not cover known target at \(time).")
            }
            if i==0 {try png(decoded,"Angel-privacy-anchor-before.png")}
            if i==2 {try png(decoded,"Angel-privacy-anchor-after.png")}
        }
        var mismatchedRefused=false
        do {
            _=try await PrivacyTracker.track(request,initial:midSeed,anchorOffset:0,reviewedTime:actual)
        } catch { mismatchedRefused=true }
        guard mismatchedRefused else {throw Failure(detail:"Unrelated reviewed source timestamp was accepted.")}
        guard try Data(contentsOf: rawURL) == original else { throw Failure(detail: "Privacy edit mutated the original.") }
        let plateProof=try await qualifyPlateOCR()
        let longProof=try await qualifyLongTrack(root)
        return "SOURCE_FRAME_PRIVACY_NOTICE_V1: actual original-frame PNG retains raw texture, immutable context survives cached export, unrelated imported photo clears it; masked MP4 separately validated. | " + longProof + " | " + plateProof + " | BIDIRECTIONAL_PRIVACY_V1: actual middle-frame OCR-independent seed, two Vision tracking directions, decoded opaque cover before and after the anchor, rejected unrelated source time. Synthetic fixture. | Real 2s MP4: blur/pixelate reduced measured checkerboard detail; local Vision tracking \(samples.count) samples, decoded opaque mask covered known moving target across split/reopen; original unchanged. Synthetic target only, review real footage."
    }
}
#endif
