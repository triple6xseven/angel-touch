// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Native preview/export color qualification using a small original synthetic
/// image and diagnostic PCM. Compare actual decoded MP4 pixels to the neutral
/// export, not just model values or a preview UI with a simulated filter.
@MainActor
enum DebugColorGradeSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private struct RGB {
        let r, g, b: Double
        var mean: Double { (r + g + b) / 3 }
        var spread: Double { max(r, g, b) - min(r, g, b) }
        var maximum: Double { max(r, g, b) }
        func distance(to other: RGB) -> Double {
            max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
        }
        var description: String {
            String(format: "(%.1f, %.1f, %.1f)", r, g, b)
        }
    }

    private static let side = 320

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let documents = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true)
        let baselineArtifact = documents.appendingPathComponent("ZXC-grade-baseline.png")
        let gradedArtifact = documents.appendingPathComponent("ZXC-grade-result.png")
        // A failed new run must not expose stale artifacts from an earlier run.
        for artifact in [baselineArtifact, gradedArtifact] where fm.fileExists(atPath: artifact.path) {
            try fm.removeItem(at: artifact)
        }
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-color-grade-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let imageURL = root.appendingPathComponent("diagnostic-color.png")
        try fixture(to: imageURL)
        let audioURL = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: audioURL) }
        let picture = try await MediaPipeline.importFile(imageURL)
        defer { try? MediaPipeline.discardUncommittedImport(picture) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        guard picture.kind == .image, audio.kind == .audio else {
            throw Failure(detail: "Synthetic color/diagnostic PCM did not import via the ordinary media flow.")
        }
        let originalPictureURL = try MediaPipeline.mediaURL(for: picture)
        let originalAudioURL = try MediaPipeline.mediaURL(for: audio)
        let originalPictureBytes = try Data(contentsOf: originalPictureURL)
        let originalAudioBytes = try Data(contentsOf: originalAudioURL)
        let unit = Int64(Project.timescale)

        // The source is dark red at left and much brighter green at right.
        // Two excluded blue outer strips detect a missed source crop. A gray
        // swatch lies at its center for exposure measurement. The first and
        // third intervals have the identical green-above-red MultiView;
        // the middle interval fits an explicit inside crop into a square,
        // leaving black top/bottom bars. The real compositor must retain
        // those exact source selections and layout through color processing.
        guard let left = UnitRegion(x: 0.05, y: 0.05, width: 0.45, height: 0.9),
              let right = UnitRegion(x: 0.5, y: 0.05, width: 0.45, height: 0.9),
              let inner = UnitRegion(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
              let stack = ClipVisualLayout(primary: left, webcam: right, cameraFraction: 0.5),
              let fitted = ClipVisualLayout(primary: inner),
              let neutral = ClipColorGrade(exposureQuarterStops: 0, contrastPercent: 100,
                                           saturationPercent: 100, warmthPercent: 0),
              let gray = ClipColorGrade(exposureQuarterStops: 0, contrastPercent: 100,
                                        saturationPercent: 0, warmthPercent: 0),
              let brighter = ClipColorGrade(exposureQuarterStops: 4, contrastPercent: 100,
                                            saturationPercent: 100, warmthPercent: 0) else {
            throw Failure(detail: "Invalid synthetic crop/grade controls.")
        }
        var first = Clip(assetID: picture.id, sourceDurationTicks: unit, timelineStartTicks: 0, track: 0)
        first.visualLayout = stack
        var second = Clip(assetID: picture.id, sourceDurationTicks: unit, timelineStartTicks: unit, track: 0)
        second.visualLayout = fitted
        var third = Clip(assetID: picture.id, sourceDurationTicks: unit, timelineStartTicks: 2 * unit, track: 0)
        third.visualLayout = stack
        let bed = Clip(assetID: audio.id, sourceDurationTicks: 3 * unit, track: 1)
        var baseline = Project(assets: [picture, audio], clips: [first, second, third, bed],
                               canvasWidth: side, canvasHeight: side)
        try baseline.validate()
        // Explicit neutral selection must not allocate a custom compositor.
        try baseline.setColorGrade(clipID: first.id, grade: neutral)
        try baseline.setColorGrade(clipID: second.id, grade: neutral)
        var graded = baseline
        try graded.setColorGrade(clipID: first.id, grade: gray)
        try graded.setColorGrade(clipID: second.id, grade: brighter)
        try graded.setColorGrade(clipID: third.id, grade: neutral)
        try graded.validate()
        guard baseline.clips.allSatisfy({ $0.colorGrade == nil }),
              graded.clips.first(where: { $0.id == first.id })?.colorGrade == gray,
              graded.clips.first(where: { $0.id == second.id })?.colorGrade == brighter,
              graded.clips.first(where: { $0.id == third.id })?.colorGrade == nil,
              graded.clips.count == baseline.clips.count else {
            throw Failure(detail: "Color-grade edits did not preserve the requested nonneutral and neutral states.")
        }
        for (reference, adjusted) in zip(baseline.clips, graded.clips) {
            var withoutGrade = adjusted
            withoutGrade.colorGrade = nil
            guard withoutGrade == reference else {
                throw Failure(detail: "Color grade changed clip timing, framing, audio or source identity.")
            }
        }

        let neutralPrepared = try await MediaPipeline.prepare(baseline)
        let gradePrepared = try await MediaPipeline.prepare(graded)
        let beforeItem = neutralPrepared.makePlayerItem()
        let gradeItem = gradePrepared.makePlayerItem()
        guard let beforeComposition = beforeItem.videoComposition,
              beforeComposition.customVideoCompositorClass == nil,
              let gradedComposition = gradeItem.videoComposition,
              let compositorClass = gradedComposition.customVideoCompositorClass,
              ObjectIdentifier(compositorClass) == ObjectIdentifier(GradeVideoCompositor.self),
              beforeComposition.renderSize == gradedComposition.renderSize,
              beforeItem.audioMix == nil, gradeItem.audioMix == nil else {
            throw Failure(detail: "Neutral bypass or actual graded preview compositor routing did not match the model.")
        }

        // AVAssetImageGenerator with the preview's actual videoComposition
        // uses the same native custom compositor as AVPlayerItem. Apple
        // documents this explicitly; this is a real pre-encode frame, not
        // a screenshot or separate grade/filter implementation.
        let preview = AVAssetImageGenerator(asset: gradeItem.asset)
        preview.videoComposition = gradedComposition
        setExactTime(preview)
        defer { preview.cancelAllCGImageGeneration() }
        let previewGray = try await frame(preview, tick: 300)
        let previewExposure = try await frame(preview, tick: 900)
        guard preview.customVideoCompositor is GradeVideoCompositor else {
            throw Failure(detail: "Preview frame extraction did not instantiate the real grade compositor.")
        }

        let neutralURL = root.appendingPathComponent("neutral.mp4")
        let gradeURL = root.appendingPathComponent("graded.mp4")
        try await MediaPipeline.export(neutralPrepared, to: neutralURL)
        let started = ProcessInfo.processInfo.systemUptime
        try await MediaPipeline.export(gradePrepared, to: gradeURL)
        let exportMS = (ProcessInfo.processInfo.systemUptime - started) * 1_000

        for file in [neutralURL, gradeURL] {
            let encoded = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await encoded.load(.duration)
            let videoTracks = try await encoded.loadTracks(withMediaType: .video)
            let audioTracks = try await encoded.loadTracks(withMediaType: .audio)
            guard duration.isNumeric, abs(duration.seconds - 3) <= 0.1,
                  videoTracks.count == 1, audioTracks.count == 1 else {
                throw Failure(detail: "Neutral/graded MP4 lost its 3s timeline, picture or diagnostic sound.")
            }
        }
        let beforeAudio = try await AudioEvidence.samples(url: neutralURL, start: 0, duration: 3)
        let afterAudio = try await AudioEvidence.samples(url: gradeURL, start: 0, duration: 3)
        guard beforeAudio.count == 12, afterAudio.count == beforeAudio.count,
              beforeAudio.contains(where: { ($0.audioRMS ?? 0) > 0.10 }),
              zip(beforeAudio, afterAudio).allSatisfy({ pair in
                  guard let a = pair.0.audioRMS, let b = pair.1.audioRMS else { return false }
                  return abs(pair.0.time - pair.1.time) < 0.002 && abs(a - b) <= 0.04
              }) else {
            throw Failure(detail: "Color processing altered actual decoded audio energy or lost the diagnostic sound.")
        }

        let referenceGenerator = generator(neutralURL), resultGenerator = generator(gradeURL)
        defer {
            referenceGenerator.cancelAllCGImageGeneration()
            resultGenerator.cancelAllCGImageGeneration()
        }
        let baselineStack = try await frame(referenceGenerator, tick: 300)
        let resultStack = try await frame(resultGenerator, tick: 300)
        let beforeTop = try pixel(baselineStack, x: side / 2, y: side / 4)
        let beforeBottom = try pixel(baselineStack, x: side / 2, y: side * 3 / 4)
        let afterTop = try pixel(resultStack, x: side / 2, y: side / 4)
        let afterBottom = try pixel(resultStack, x: side / 2, y: side * 3 / 4)
        let expectedTop = encode(luminance(beforeTop)) * 255
        let expectedBottom = encode(luminance(beforeBottom)) * 255
        let previewTop = try pixel(previewGray, x: side / 2, y: side / 4)
        let previewBottom = try pixel(previewGray, x: side / 2, y: side * 3 / 4)
        guard isGreen(beforeTop), isRed(beforeBottom),
              afterTop.spread <= 8, afterBottom.spread <= 8,
              abs(afterTop.mean - expectedTop) <= 16,
              abs(afterBottom.mean - expectedBottom) <= 16,
              afterTop.mean - afterBottom.mean >= 40 else {
            // Diagnostics must not obscure the primary measured failure.
            // Static 2–3s clip was observed to encode a sample at exactly
            // 2.0s; request that exact timestamp, not its assumed duration.
            var diagnostic = "custom neutral unavailable"
            do {
                let custom = try await frame(resultGenerator, tick: 1_200)
                let native = try await frame(preview, tick: 1_200)
                let t = try pixel(custom, x: side / 2, y: side / 4)
                let b = try pixel(custom, x: side / 2, y: side * 3 / 4)
                let pt = try pixel(native, x: side / 2, y: side / 4)
                let pb = try pixel(native, x: side / 2, y: side * 3 / 4)
                diagnostic = "custom neutral encoded \(t.description)/\(b.description); custom neutral preview \(pt.description)/\(pb.description); custom neutral predicted grayscale \(encode(luminance(t)) * 255)/\(encode(luminance(b)) * 255)"
            } catch {
                if Task.isCancelled { throw CancellationError() }
                diagnostic += ": \(error.localizedDescription)"
            }
            throw Failure(detail: "Saturation-zero export did not preserve the real MultiView geometry or luminance: neutral top \(beforeTop.description), bottom \(beforeBottom.description); graded top \(afterTop.description), bottom \(afterBottom.description); expected \(expectedTop)/\(expectedBottom); graded preview \(previewTop.description)/\(previewBottom.description); \(diagnostic).")
        }
        guard previewTop.spread <= 8, previewBottom.spread <= 8,
              previewTop.distance(to: afterTop) <= 14, previewBottom.distance(to: afterBottom) <= 14 else {
            throw Failure(detail: "Actual preview-composition grayscale frame disagreed with the decoded graded MP4: \(previewTop.description)/\(previewBottom.description) vs \(afterTop.description)/\(afterBottom.description).")
        }

        let baselineFit = try await frame(referenceGenerator, tick: 900)
        let resultFit = try await frame(resultGenerator, tick: 900)
        let baselineGray = try pixel(baselineFit, x: side / 2, y: side / 2)
        let resultGray = try pixel(resultFit, x: side / 2, y: side / 2)
        let expectedExposure = RGB(r: exposed(baselineGray.r), g: exposed(baselineGray.g),
                                   b: exposed(baselineGray.b))
        guard baselineGray.mean > 50, baselineGray.mean < 110, baselineGray.spread <= 10,
              resultGray.spread <= 10, resultGray.mean >= baselineGray.mean + 20,
              resultGray.distance(to: expectedExposure) <= 16 else {
            throw Failure(detail: "Exposure +1 stop did not lighten the actual linear-SDR gray patch as expected: \(baselineGray.description) → \(resultGray.description), predicted \(expectedExposure.description).")
        }
        let previewGrayPatch = try pixel(previewExposure, x: side / 2, y: side / 2)
        guard previewGrayPatch.distance(to: resultGray) <= 14 else {
            throw Failure(detail: "Actual exposure preview frame disagreed with the graded encoded MP4.")
        }
        // The fit is an explicit inside crop, so the two blue outer strips
        // cannot appear at the canvas's left/right content edges. The black
        // bars must be ungraded, even when exposure is raised.
        for image in [baselineFit, resultFit, previewExposure] {
            let top = try pixel(image, x: side / 2, y: 20)
            let bottom = try pixel(image, x: side / 2, y: side - 20)
            let leftEdge = try pixel(image, x: 12, y: side / 2)
            let rightEdge = try pixel(image, x: side - 12, y: side / 2)
            guard top.maximum <= 10, bottom.maximum <= 10,
                  isRed(leftEdge), isGreen(rightEdge) else {
                throw Failure(detail: "Grading altered black letterboxing, source crop, or color-region geometry.")
            }
        }

        // The graph uses the custom compositor for the entire project; the
        // adjacent ungraded MultiView clip must still have its original colors
        // and layout, not inherit the previous frame's grading state.
        // Exact sample at the beginning of the static third clip. No
        // unsupported assumption about an encoded still's sample duration.
        let neutralAdjacent = try await frame(referenceGenerator, tick: 1_200)
        let gradedAdjacent = try await frame(resultGenerator, tick: 1_200)
        let previewAdjacent = try await frame(preview, tick: 1_200)
        let neutralAdjacentTop = try pixel(neutralAdjacent, x: side / 2, y: side / 4)
        let neutralAdjacentBottom = try pixel(neutralAdjacent, x: side / 2, y: side * 3 / 4)
        let adjacentTop = try pixel(gradedAdjacent, x: side / 2, y: side / 4)
        let adjacentBottom = try pixel(gradedAdjacent, x: side / 2, y: side * 3 / 4)
        guard isGreen(adjacentTop), isRed(adjacentBottom),
              adjacentTop.distance(to: neutralAdjacentTop) <= 14,
              adjacentBottom.distance(to: neutralAdjacentBottom) <= 14,
              try pixel(previewAdjacent, x: side / 2, y: side / 4).distance(to: adjacentTop) <= 14,
              try pixel(previewAdjacent, x: side / 2, y: side * 3 / 4).distance(to: adjacentBottom) <= 14 else {
            throw Failure(detail: "Grade leaked into an adjacent neutral clip or changed its MultiView placement.")
        }

        // The parallel project update introduced picture-only dips. The
        // custom grade path must not silently discard the same transition.
        let dipReceipt: String
        do {
            dipReceipt = try await qualifyGradedDip(project: graded, into: second.id,
                                                    left: afterTop, right: resultGray, in: root)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure(detail: "Clean grade passed the color, geometry, neutral adjacency and audio gates: grayscale \(afterTop.description)/\(afterBottom.description), preview \(previewTop.description)/\(previewBottom.description), exposure \(resultGray.description). Graded dip integration failed: \(error.localizedDescription)")
        }

        // Also qualify the streaming caption exporter with the prepared
        // custom grade graph. A one-second Bold caption must remain yellow
        // above the desaturated picture (the grade must not affect the later
        // caption overlay), and audio must survive. No extra source media.
        guard let shortPicture = graded.clips.first(where: { $0.id == first.id }) else {
            throw Failure(detail: "Graded clip was not available for the integration control.")
        }
        let captionReceipt = try await qualifyGradedCaption(
            picture: picture, clip: shortPicture, audio: audio, referenceTop: afterTop, in: root)
        guard neutralPrepared.makePlayerItem().videoComposition?.customVideoCompositorClass == nil,
              try Data(contentsOf: originalPictureURL) == originalPictureBytes,
              try Data(contentsOf: originalAudioURL) == originalAudioBytes else {
            throw Failure(detail: "Grading changed the clean preview path or original imported media.")
        }
        try Task.checkCancellation()
        // Artifacts are actual decoded frames of the same selected timeline
        // instant. Do not construct an image to imitate a successful render.
        try savePair(baseline: baselineStack, graded: resultStack, temporaryDirectory: root,
                     baselineURL: baselineArtifact, gradedURL: gradedArtifact)
        let effectReceipt = try await qualifyTimedGlow(in: root, documents: documents)
        let shakeReceipt = try await qualifyCameraShake(in: root, documents: documents)
        let lensReceipt = try await qualifyLensEffects(in: root, documents: documents)
        return String(format: "Native color grade: neutral compositor bypass, actual preview custom compositor, 3s 320×320 MP4s with matching decoded diagnostic audio. MultiView green/red %@/%@ → grayscale %@/%@; exposure +1 stop gray %@ → %@ (linear-SDR predicted %@). Black letterbox, explicit inside crop, adjacent ungraded clip, preview/export agreement and original bytes verified. %@ Same-time decoded PNGs in Documents. Graded export %.3f ms. Synthetic-only, no device performance claim.",
                      beforeTop.description, beforeBottom.description, afterTop.description, afterBottom.description,
                      baselineGray.description, resultGray.description, expectedExposure.description, captionReceipt + " " + dipReceipt + " " + effectReceipt + " " + shakeReceipt + " " + lensReceipt, exportMS)
    }

    /// One actual timeline/MP4 contains neutral, vignette and tilt-shift
    /// intervals of the same original synthetic still. Real decoded contrast
    /// witnesses must show selective focus, not a whole-frame filter.
    private static func qualifyLensEffects(in root: URL, documents: URL) async throws -> String {
        let path = root.appendingPathComponent("lens-fixture.png")
        guard let ctx = CGContext(data:nil,width:320,height:192,bitsPerComponent:8,bytesPerRow:320*4,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Cannot create lens fixture.") }
        ctx.setFillColor(red:0.66,green:0.66,blue:0.66,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:320,height:192))
        for y in [4,84,168] {
            for i in 0..<8 {
                let v: CGFloat = i.isMultiple(of:2) ? 0.95 : 0.07
                ctx.setFillColor(red:v,green:v,blue:v,alpha:1)
                ctx.fill(CGRect(x:40+i*10,y:y,width:10,height:20))
            }
        }
        guard let image = ctx.makeImage(), let writer = CGImageDestinationCreateWithURL(path as CFURL,
                        UTType.png.identifier as CFString,1,nil) else { throw Failure(detail: "Lens PNG unavailable.") }
        CGImageDestinationAddImage(writer,image,nil)
        guard CGImageDestinationFinalize(writer) else { throw Failure(detail: "Lens PNG write failed.") }
        let asset = try await MediaPipeline.importFile(path)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let original = try MediaPipeline.mediaURL(for:asset), bytes = try Data(contentsOf:original)
        let base = Clip(assetID:asset.id,sourceDurationTicks:600)
        let vignette = Clip(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:600)
        let tilt = Clip(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:1200)
        var project = Project(assets:[asset],clips:[base,vignette,tilt],canvasWidth:side,canvasHeight:side)
        guard let v = TimedPictureEffect(style:.lensVignette,intensityPercent:100,envelope:.steady,sourceStart:0,sourceDuration:600),
              let t = TimedPictureEffect(style:.tiltShift,intensityPercent:100,envelope:.steady,sourceStart:0,sourceDuration:600)
        else { throw Failure(detail: "Lens descriptors unavailable.") }
        try project.setPictureEffect(clipID:vignette.id,effect:v)
        try project.setPictureEffect(clipID:tilt.id,effect:t)
        let reopened = try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
        guard project == reopened else { throw Failure(detail: "Lens effects lost on reopen.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let player = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset:player.asset)
        preview.videoComposition = player.videoComposition; setExactTime(preview)
        let movie = root.appendingPathComponent("lens.mp4")
        try await MediaPipeline.export(prepared,to:movie)
        let encoded = generator(movie)
        let a = try await frame(encoded,tick:0)
        let b = try await frame(encoded,tick:600)
        let c = try await frame(encoded,tick:1200)
        let vb = try await frame(preview,tick:600)
        let tc = try await frame(preview,tick:1200)
        let centerA = try pixel(a,x:160,y:160), centerB = try pixel(b,x:160,y:160)
        let edgeA = try pixel(a,x:12,y:160), edgeB = try pixel(b,x:12,y:160)
        func contrast(_ f:CGImage,y:Int) throws -> Double {
            let light = try pixel(f,x:45,y:y), dark = try pixel(f,x:55,y:y)
            return abs(light.mean-dark.mean)
        }
        let sharpCenter = try contrast(a,y:160), heldCenter = try contrast(c,y:160)
        let sharpEdge = try contrast(a,y:78), softEdge = try contrast(c,y:78)
        let vbEdge = try pixel(vb,x:12,y:160), tcEdge = try contrast(tc,y:78)
        guard centerA.distance(to:centerB) < 14, edgeA.mean-edgeB.mean > 25,
              edgeB.distance(to:vbEdge) < 20,
              sharpCenter > 120, heldCenter > sharpCenter*0.85,
              sharpEdge > 120, softEdge < sharpEdge*0.55, abs(softEdge-tcEdge) < 25,
              try pixel(b,x:160,y:20).maximum <= 10,
              try pixel(c,x:160,y:20).maximum <= 10,
              try Data(contentsOf:original) == bytes else {
            throw Failure(detail: "Lens proof: center \(centerA.description)/\(centerB.description), edge \(edgeA.description)/\(edgeB.description), focus \(sharpCenter)/\(heldCenter), blur \(sharpEdge)/\(softEdge), preview \(tcEdge).")
        }
        try savePair(baseline:a,graded:b,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-lens-off.png"),gradedURL:documents.appendingPathComponent("ZXC-lens-vignette.png"))
        try savePair(baseline:a,graded:c,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-lens-off.png"),gradedURL:documents.appendingPathComponent("ZXC-lens-tilt.png"))
        let transitionReceipt=try await qualifyCreativeTransitions(asset:asset,original:original,bytes:bytes,root:root,documents:documents)
        return "LENS_EFFECTS_V1: actual MP4 vignette edge \(edgeA.mean)→\(edgeB.mean), center retained; tilt-shift center contrast \(sharpCenter)→\(heldCenter), outer contrast \(sharpEdge)→\(softEdge), preview parity, black bars and original unchanged. Artistic focus, no depth model. " + transitionReceipt
    }

    private static func qualifyCreativeTransitions(asset:MediaAsset,original:URL,bytes:Data,root:URL,documents:URL) async throws -> String {
        let audioURL=root.appendingPathComponent("transition-diagnostic.wav")
        try DebugAudioMixSmoke.writeDiagnosticWave(audioURL,frequency:440,early:0.15,later:0.15,length:4)
        let audio=try await MediaPipeline.importFile(audioURL)
        defer {try? MediaPipeline.discardUncommittedImport(audio)}
        let sourceAudio=try MediaPipeline.mediaURL(for:audio),audioBytes=try Data(contentsOf:sourceAudio)
        let clips=(0..<4).map {Clip(assetID:asset.id,sourceDurationTicks:600,timelineStartTicks:Int64($0)*600)}
        let sound=Clip(assetID:audio.id,sourceDurationTicks:2400,track:1)
        var project=Project(assets:[asset,audio],clips:clips+[sound],canvasWidth:side,canvasHeight:side)
        try project.setTransition(into:clips[1].id,durationTicks:240,style:.white)
        try project.setTransition(into:clips[2].id,durationTicks:240,style:.softBlur)
        try project.setTransition(into:clips[3].id,durationTicks:240,style:.zoom)
        let reopened=try JSONDecoder().decode(Project.self,from:JSONEncoder().encode(project))
        guard project==reopened,reopened.clips==clips+[sound] else {throw Failure(detail:"Creative transitions changed source timing.")}
        let prepared=try await MediaPipeline.prepare(reopened),player=prepared.makePlayerItem()
        let preview=AVAssetImageGenerator(asset:player.asset)
        preview.videoComposition=player.videoComposition;setExactTime(preview)
        let movie=root.appendingPathComponent("creative-transitions.mp4")
        try await MediaPipeline.export(prepared,to:movie)
        let av=AVURLAsset(url:movie),length=try await av.load(.duration).seconds
        let dec=generator(movie)
        let base=try await frame(dec,tick:0),white=try await frame(dec,tick:600)
        let blur=try await frame(dec,tick:1200),zoom=try await frame(dec,tick:1800)
        let pw=try await frame(preview,tick:600),pb=try await frame(preview,tick:1200),pz=try await frame(preview,tick:1800)
        let centralWhite=try pixel(white,x:160,y:160),previewWhite=try pixel(pw,x:160,y:160)
        func contrast(_ f:CGImage)throws->Double {
            let a=try pixel(f,x:45,y:160),b=try pixel(f,x:55,y:160)
            return abs(a.mean-b.mean)
        }
        let baseContrast=try contrast(base),blurContrast=try contrast(blur),previewContrast=try contrast(pb)
        let baseEdge=try pixel(base,x:12,y:160),zoomEdge=try pixel(zoom,x:12,y:160),previewEdge=try pixel(pz,x:12,y:160)
        let audioBefore=try await DebugAudioMixSmoke.rms(movie,start:0.2)
        let audioDuring=try await DebugAudioMixSmoke.rms(movie,start:1.9)
        guard abs(length-4)<0.08,centralWhite.mean>235,centralWhite.distance(to:previewWhite)<15,
              baseContrast>120,blurContrast<baseContrast*0.55,abs(blurContrast-previewContrast)<25,
              abs(zoomEdge.mean-baseEdge.mean)>20,zoomEdge.distance(to:previewEdge)<20,
              audioBefore>0.04,(0.85...1.15).contains(audioDuring/audioBefore),
              try Data(contentsOf:original)==bytes,try Data(contentsOf:sourceAudio)==audioBytes else {
            throw Failure(detail:"Creative transition proof white \(centralWhite.mean), blur \(baseContrast)/\(blurContrast), zoom \(baseEdge.mean)/\(zoomEdge.mean), audio \(audioBefore)/\(audioDuring), duration \(length).")
        }
        try savePair(baseline:white,graded:blur,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-transition-white.png"),gradedURL:documents.appendingPathComponent("ZXC-transition-blur.png"))
        try savePair(baseline:base,graded:zoom,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-transition-base.png"),gradedURL:documents.appendingPathComponent("ZXC-transition-zoom.png"))
        return "CREATIVE_TRANSITIONS_V1: actual 4s MP4 white \(centralWhite.mean), blur \(baseContrast)→\(blurContrast), zoom edge \(baseEdge.mean)→\(zoomEdge.mean), preview parity and PCM \(audioBefore)/\(audioDuring); original and clock preserved."
    }

    private static func qualifyTimedGlow(in root: URL, documents: URL) async throws -> String {
        let path = root.appendingPathComponent("glow-fixture.png")
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: 320, height: 192, bitsPerComponent: 8,
                                  bytesPerRow: 320 * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Cannot create glow fixture.") }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 192))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 140, y: 76, width: 40, height: 40))
        // Saturated highlight and separate far, below-threshold patches.
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 76, y: 84, width: 20, height: 24))
        ctx.setFillColor(red: 0.45, green: 0.20, blue: 0.15, alpha: 1)
        ctx.fill(CGRect(x: 24, y: 80, width: 30, height: 32))
        ctx.setFillColor(red: 0.42, green: 0.42, blue: 0.42, alpha: 1)
        ctx.fill(CGRect(x: 260, y: 80, width: 40, height: 32))
        guard let image = ctx.makeImage(), let writer = CGImageDestinationCreateWithURL(path as CFURL,
            UTType.png.identifier as CFString, 1, nil) else { throw Failure(detail: "Cannot render glow fixture.") }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Failure(detail: "Cannot write glow fixture.") }
        let asset = try await MediaPipeline.importFile(path)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let source = try MediaPipeline.mediaURL(for: asset)
        let bytes = try Data(contentsOf: source)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        var project = Project(assets: [asset], clips: [clip], canvasWidth: side, canvasHeight: side)
        guard let effect = TimedPictureEffect(intensityPercent: 100, envelope: .breathe, sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Invalid timed glow.") }
        try project.setPictureEffect(clipID: clip.id, effect: effect)
        let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        guard decoded == project else { throw Failure(detail: "Timed effect project roundtrip failed.") }
        let prepared = try await MediaPipeline.prepare(decoded)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let peakPreview = try await frame(preview, tick: 900)
        let movie = root.appendingPathComponent("glow.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let exported = generator(movie)
        let start = try await frame(exported, tick: 0), half = try await frame(exported, tick: 180), peak = try await frame(exported, tick: 900)
        // The probe lies directly outside the bright square, entirely in
        // originally black content. It must gain light, while letterbox
        // remains black and native preview agrees with the decoded output.
        let a = try pixel(start, x: 136, y: 160)
        let mid = try pixel(half, x: 136, y: 160)
        let b = try pixel(peak, x: 136, y: 160)
        let c = try pixel(peakPreview, x: 136, y: 160)
        let letter = try pixel(peak, x: 160, y: 20)
        let nearColorBefore = try pixel(start, x: 72, y: 160)
        let nearColorAfter = try pixel(peak, x: 72, y: 160)
        let farRedBefore = try pixel(start, x: 39, y: 160)
        let farRedAfter = try pixel(peak, x: 39, y: 160)
        let farGrayBefore = try pixel(start, x: 280, y: 160)
        let farGrayAfter = try pixel(peak, x: 280, y: 160)
        guard a.mean < 15, mid.mean >= a.mean + 3, b.mean >= mid.mean + 3, b.mean >= a.mean + 10,
              b.distance(to: c) <= 16, letter.maximum <= 10,
              nearColorAfter.r >= nearColorBefore.r + 10,
              nearColorAfter.r > nearColorAfter.g + 10, nearColorAfter.r > nearColorAfter.b + 10,
              farRedBefore.distance(to: farRedAfter) <= 12, farGrayBefore.distance(to: farGrayAfter) <= 12,
              try Data(contentsOf: source) == bytes else {
            throw Failure(detail: "Timed localized bloom: start \(a.description), half \(mid.description), peak \(b.description), preview \(c.description), colored \(nearColorAfter.description), far deltas \(farRedBefore.distance(to: farRedAfter)), \(farGrayBefore.distance(to: farGrayAfter)), bar \(letter.description).")
        }
        try savePair(baseline: start, graded: peak, temporaryDirectory: root,
                     baselineURL: documents.appendingPathComponent("ZXC-effect-start.png"),
                     gradedURL: documents.appendingPathComponent("ZXC-effect-peak.png"))
        let rgbReceipt = try await qualifyRGBSplit(project: project, clip: clip, source: source, bytes: bytes, root: root, documents: documents)
        let curveReceipt = try await qualifyEffectCurve(project: project, clip: clip, source: source, bytes: bytes, root: root, documents: documents)
        let keyframeReceipt = try await qualifyEffectKeyframes(project: project, clip: clip, source: source, bytes: bytes, root: root, documents: documents)
        let grainReceipt = try await qualifyFilmGrain(project: project, clip: clip, source: source, bytes: bytes, baseline: start, root: root, documents: documents)
        let stackReceipt = try await qualifyEffectStack(project: project, clip: clip, source: source, bytes: bytes, root: root, documents: documents)
        return "TIMED_GLOW_V1: actual native preview and MP4 start/half/peak: \(a.description) to \(mid.description) to \(b.description), preview \(c.description); localized colored halo, far SDR colors, black letterbox and original PNG preserved. " + rgbReceipt + " " + curveReceipt + " " + keyframeReceipt + " " + grainReceipt + " " + stackReceipt
    }

    private static func qualifyEffectStack(project: Project, clip: Clip, source: URL, bytes: Data,
                                           root: URL, documents: URL) async throws -> String {
        var candidate = project
        guard let rgb = TimedPictureEffect(style: .rgbSplit, intensityPercent: 100, envelope: .steady,
                sourceStart: 0, sourceDuration: 1800),
              let glow = TimedPictureEffect(intensityPercent: 100, envelope: .steady,
                sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Effect stack descriptor unavailable.") }
        try candidate.setPictureEffects(clipID: clip.id, effects: [rgb,glow])
        let roundtrip = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(candidate))
        guard roundtrip == candidate, roundtrip.clips[0].pictureEffects == [rgb,glow] else {
            throw Failure(detail: "Effect stack order/roundtrip changed.")
        }
        let prepared = try await MediaPipeline.prepare(roundtrip)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let pre = try await frame(preview, tick: 900)
        let movie = root.appendingPathComponent("effect-stack.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = try await frame(generator(movie), tick: 900)
        let singleURL = documents.appendingPathComponent("ZXC-rgb-export.png")
        guard let imageSource = CGImageSourceCreateWithURL(singleURL as CFURL, nil),
              let single = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)
        else { throw Failure(detail: "Single-effect comparison PNG unavailable.") }
        let left = try pixel(decoded,x:136,y:160), right = try pixel(decoded,x:184,y:160)
        let off = try pixel(single,x:125,y:160), on = try pixel(decoded,x:125,y:160)
        let previewHalo = try pixel(pre,x:125,y:160)
        let bar = try pixel(decoded,x:160,y:20)
        // The channel-separated fringes must remain, while bloom lights a
        // black patch outside the displaced white square. A renderer that
        // only keeps the first/last descriptor cannot pass both witnesses.
        guard left.b > left.r + 25, left.b > left.g + 25,
              right.r > right.b + 25, right.r > right.g + 25,
              on.maximum >= off.maximum + 5, on.distance(to:previewHalo) <= 24,
              bar.maximum <= 10, try Data(contentsOf:source) == bytes
        else { throw Failure(detail: "Effect stack fringe/halo witnesses \(left.description)/\(right.description), \(off.description)→\(on.description), preview \(previewHalo.description).") }
        try savePair(baseline:single,graded:decoded,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-stack-single.png"),
                     gradedURL:documents.appendingPathComponent("ZXC-stack-combined.png"))
        return "EFFECT_STACK_V1: actual decoded RGB fringes \(left.description)/\(right.description), halo \(off.description)→\(on.description), preview \(previewHalo.description); source/bar preserved; ordered v10 roundtrip."
    }

    private static func qualifyFilmGrain(project: Project, clip: Clip, source: URL, bytes: Data, baseline: CGImage,
                                         root: URL, documents: URL) async throws -> String {
        var candidate = project
        guard let effect = TimedPictureEffect(style: .filmGrain, intensityPercent: 100,
            envelope: .steady, sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Film grain descriptor unavailable.") }
        try candidate.setPictureEffect(clipID: clip.id, effect: effect)
        let prepared = try await MediaPipeline.prepare(candidate)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let before = try await frame(preview, tick: 100)
        let movie = root.appendingPathComponent("film-grain.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = generator(movie)
        let a = try await frame(decoded, tick: 100)
        let b = try await frame(decoded, tick: 240)
        // Inspect the interior of a truly flat gray patch, away from every
        // edge; single-pixel variance, not a smoothed mean, proves texture.
        func patch(_ image: CGImage) throws -> [Double] {
            let w = 28, h = 22
            guard let part = image.cropping(to: CGRect(x: 266, y: 149, width: w, height: h)),
                  let space = CGColorSpace(name: CGColorSpace.sRGB)
            else { throw Failure(detail: "Film grain patch unavailable.") }
            var rgb = [UInt8](repeating: 0, count: w*h*4)
            let drawn = rgb.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w*4, space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                    CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.setBlendMode(.copy)
                context.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
            }
            guard drawn else { throw Failure(detail: "Film grain patch could not decode.") }
            var samples: [Double] = []
            samples.reserveCapacity(w * h)
            for i in stride(from: 0, to: rgb.count, by: 4) {
                let red = Double(rgb[i])
                let green = Double(rgb[i + 1])
                let blue = Double(rgb[i + 2])
                let average = (red + green + blue) / 3.0
                samples.append(average)
            }
            return samples
        }
        func stats(_ p: [Double]) -> (mean: Double, sigma: Double) {
            let m = p.reduce(0,+) / Double(p.count)
            return (m, sqrt(p.reduce(0) { $0 + ($1-m)*($1-m) } / Double(p.count)))
        }
        func delta(_ a: [Double], _ b: [Double]) -> Double {
            zip(a,b).reduce(0) { $0 + abs($1.0-$1.1) } / Double(a.count)
        }
        let base = try patch(baseline), first = try patch(a), second = try patch(b), pre = try patch(before)
        let off = stats(base), on = stats(first), next = stats(second), native = stats(pre)
        let change = delta(first, second), parity = delta(first, pre)
        let bar = try pixel(a, x: 160, y: 20), white = try pixel(a, x: 160, y: 160)
        guard on.sigma > off.sigma + 2, next.sigma > off.sigma + 2, native.sigma > off.sigma + 2,
              abs(on.mean-off.mean) <= 12, abs(next.mean-off.mean) <= 12,
              change >= 2, parity <= 22,
              bar.maximum <= 10, white.mean >= 220, try Data(contentsOf: source) == bytes
        else { throw Failure(detail: "Film grain baseline sigma \(off.sigma), encoded \(on.sigma)/\(next.sigma), preview \(native.sigma), mean \(off.mean)/\(on.mean), phase delta \(change), parity \(parity).") }
        try savePair(baseline: baseline, graded: a, temporaryDirectory: root,
            baselineURL: documents.appendingPathComponent("ZXC-grain-off.png"),
            gradedURL: documents.appendingPathComponent("ZXC-grain-on.png"))
        return "FILM_GRAIN_V1: decoded gray-patch sigma \(off.sigma)→\(on.sigma)/\(next.sigma), preview \(native.sigma), phase delta \(change), parity \(parity); gray mean/bar/white/original preserved."
    }

    private static func qualifyEffectCurve(project: Project, clip: Clip, source: URL, bytes: Data,
                                           root: URL, documents: URL) async throws -> String {
        var candidate = project
        guard let effect = TimedPictureEffect(intensityPercent: 100, envelope: .custom,
            sourceStart: 0, sourceDuration: 1800, controlPoints: [0, 100, 0, 50, 0])
        else { throw Failure(detail: "Invalid custom effect curve.") }
        try candidate.setPictureEffect(clipID: clip.id, effect: effect)
        let roundtrip = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(candidate))
        guard roundtrip == candidate else { throw Failure(detail: "Custom curve roundtrip changed data.") }
        let prepared = try await MediaPipeline.prepare(roundtrip)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let previewPeak = try await frame(preview, tick: 440)
        let movie = root.appendingPathComponent("effect-curve.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = generator(movie)
        let first = try await frame(decoded, tick: 440)
        let trough = try await frame(decoded, tick: 900)
        let second = try await frame(decoded, tick: 1360)
        let a = try pixel(first, x: 136, y: 160)
        let b = try pixel(trough, x: 136, y: 160)
        let c = try pixel(second, x: 136, y: 160)
        let p = try pixel(previewPeak, x: 136, y: 160)
        let bar = try pixel(first, x: 160, y: 20)
        guard a.mean > c.mean + 10, c.mean > b.mean + 10, b.mean < 15,
              a.distance(to: p) <= 16, bar.maximum <= 10,
              try Data(contentsOf: source) == bytes else {
            throw Failure(detail: "Custom curve MP4 first/trough/second/preview: \(a.description) / \(b.description) / \(c.description) / \(p.description).")
        }
        try savePair(baseline: trough, graded: first, temporaryDirectory: root,
            baselineURL: documents.appendingPathComponent("ZXC-curve-trough.png"),
            gradedURL: documents.appendingPathComponent("ZXC-curve-peak.png"))
        return "EFFECT_CURVE_V1: actual MP4 first/trough/second \(a.description)/\(b.description)/\(c.description), preview \(p.description); original and bars preserved."
    }

    private static func qualifyEffectKeyframes(project: Project, clip: Clip, source: URL, bytes: Data,
                                               root: URL, documents: URL) async throws -> String {
        var candidate = project
        let points = [EffectKeyframeCurve.Keyframe(position: 0, value: 0),
                      .init(position: 200, value: 100), .init(position: 300, value: 0),
                      .init(position: 600, value: 0), .init(position: 800, value: 55),
                      .init(position: 1000, value: 0)]
        guard let curve = EffectKeyframeCurve(points: points),
              let effect = TimedPictureEffect(intensityPercent: 100, envelope: .keyframes,
                  sourceStart: 0, sourceDuration: 1800, keyframeCurve: curve)
        else { throw Failure(detail: "Invalid free keyframe fixture.") }
        try candidate.setPictureEffect(clipID: clip.id, effect: effect)
        // The second peak must retain the original absolute source position.
        try candidate.split(clipID: clip.id, atTimelineTick: 1000)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(candidate))
        guard reopened == candidate, reopened.clips.allSatisfy({ $0.pictureEffect == effect }) else {
            throw Failure(detail: "Keyframes changed after split/reopen.")
        }
        let prepared = try await MediaPipeline.prepare(reopened)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let previewPeak = try await frame(preview, tick: 360)
        let movie = root.appendingPathComponent("effect-keyframes.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = generator(movie)
        let peak = try await frame(decoded, tick: 360)
        let trough = try await frame(decoded, tick: 540)
        let second = try await frame(decoded, tick: 1440)
        let a = try pixel(peak, x: 136, y: 160)
        let b = try pixel(trough, x: 136, y: 160)
        let c = try pixel(second, x: 136, y: 160)
        let p = try pixel(previewPeak, x: 136, y: 160)
        let bar = try pixel(peak, x: 160, y: 20)
        guard a.mean > c.mean + 10, c.mean > b.mean + 10, b.mean < 15,
              a.distance(to: p) <= 16, bar.maximum <= 10,
              try Data(contentsOf: source) == bytes else {
            throw Failure(detail: "Free keyframes peak/trough/second/preview: \(a.description) / \(b.description) / \(c.description) / \(p.description).")
        }
        try savePair(baseline: trough, graded: peak, temporaryDirectory: root,
            baselineURL: documents.appendingPathComponent("ZXC-keys-trough.png"),
            gradedURL: documents.appendingPathComponent("ZXC-keys-peak.png"))
        return "EFFECT_KEYFRAMES_V1: actual MP4 at source 20/30/80% \(a.description)/\(b.description)/\(c.description), preview \(p.description); split/reopen retained source anchor; original and bars preserved."
    }

    private static func qualifyRGBSplit(project: Project, clip: Clip, source: URL, bytes: Data,
                                        root: URL, documents: URL) async throws -> String {
        var split = project
        guard let effect = TimedPictureEffect(style: .rgbSplit, intensityPercent: 100, envelope: .steady,
                                              sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Invalid RGB split.") }
        try split.setPictureEffect(clipID: clip.id, effect: effect)
        let prepared = try await MediaPipeline.prepare(split)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let beforeEncode = try await frame(preview, tick: 900)
        let movie = root.appendingPathComponent("rgb-split.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = try await frame(generator(movie), tick: 900)
        let left = try pixel(decoded, x: 136, y: 160)
        let right = try pixel(decoded, x: 184, y: 160)
        let center = try pixel(decoded, x: 160, y: 160)
        let bar = try pixel(decoded, x: 160, y: 20)
        let previewLeft = try pixel(beforeEncode, x: 136, y: 160)
        let previewRight = try pixel(beforeEncode, x: 184, y: 160)
        guard left.b > left.r + 35, left.b > left.g + 35,
              right.r > right.b + 35, right.r > right.g + 35,
              center.mean >= 220, center.spread <= 15, bar.maximum <= 10,
              left.distance(to: previewLeft) <= 28, right.distance(to: previewRight) <= 28,
              try Data(contentsOf: source) == bytes
        else { throw Failure(detail: "RGB split actual left/right/center/bar did not match expected channel direction: \(left.description), \(right.description), \(center.description), \(bar.description).") }
        try savePair(baseline: beforeEncode, graded: decoded, temporaryDirectory: root,
                     baselineURL: documents.appendingPathComponent("ZXC-rgb-preview.png"),
                     gradedURL: documents.appendingPathComponent("ZXC-rgb-export.png"))
        return "RGB_SPLIT_V1: actual preview and decoded MP4 blue/red fringes \(left.description)/\(right.description), stationary white center \(center.description), black bars and source unchanged."
    }

    private static func qualifyCameraShake(in root: URL, documents: URL) async throws -> String {
        let path = root.appendingPathComponent("shake-fixture.png")
        guard let ctx = CGContext(data: nil, width: 320, height: 192, bitsPerComponent: 8,
                                  bytesPerRow: 1280, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Cannot create shake fixture.") }
        ctx.setFillColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 192))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 144, y: 80, width: 32, height: 32))
        guard let image = ctx.makeImage(), let writer = CGImageDestinationCreateWithURL(path as CFURL,
            UTType.png.identifier as CFString, 1, nil) else { throw Failure(detail: "Cannot generate shake PNG.") }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw Failure(detail: "Cannot write shake PNG.") }
        let asset = try await MediaPipeline.importFile(path)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let original = try MediaPipeline.mediaURL(for: asset)
        let bytes = try Data(contentsOf: original)
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        var project = Project(assets: [asset], clips: [clip], canvasWidth: side, canvasHeight: side)
        guard let shake = TimedPictureEffect(style: .cameraShake, intensityPercent: 100, envelope: .steady,
                                             sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Invalid shake descriptor.") }
        try project.setPictureEffect(clipID: clip.id, effect: shake)
        let prepared = try await MediaPipeline.prepare(project)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let movie = root.appendingPathComponent("shake.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = generator(movie)
        // The deterministic waveform has two well-separated horizontal
        // extrema at these exact 30fps ticks. Use decoded pixels, not metadata.
        let first = try await frame(decoded, tick: 680)
        let second = try await frame(decoded, tick: 1180)
        let previewA = try await frame(preview, tick: 680)
        let previewB = try await frame(preview, tick: 1180)
        func centerX(_ frame: CGImage) throws -> Double {
            guard let patch = frame.cropping(to: CGRect(x: 96, y: 96, width: 128, height: 128))
            else { throw Failure(detail: "Cannot sample shake centroid.") }
            let w = 128, h = 128
            var rgba = [UInt8](repeating: 0, count: w*h*4)
            let success = rgba.withUnsafeMutableBytes { raw -> Bool in
                guard let draw = CGContext(data: raw.baseAddress, width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: w*4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                draw.draw(patch, in:CGRect(x:0,y:0,width:w,height:h))
                return true
            }
            guard success else { throw Failure(detail: "Cannot rasterize shake centroid.") }
            var sum = 0.0, count = 0
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y*w+x)*4
                    if min(rgba[i], rgba[i+1], rgba[i+2]) > 220 {
                        sum += Double(96+x)+0.5; count += 1
                    }
                }
            }
            guard count > 200 else { throw Failure(detail: "Shake centroid lost white target.") }
            return sum / Double(count)
        }
        let a = try centerX(first), b = try centerX(second)
        let pa = try centerX(previewA), pb = try centerX(previewB)
        guard let poseA = TimedPictureEffect.shakePose(seconds: 680.0/600, amount: 1),
              let poseB = TimedPictureEffect.shakePose(seconds: 1180.0/600, amount: 1),
              abs(a - (160 + poseA.x * 320)) < 3, abs(b - (160 + poseB.x * 320)) < 3,
              abs(a-pa) < 2, abs(b-pb) < 2, b-a > 12
        else { throw Failure(detail: "Camera shake preview/encoded centroid mismatch: \(a)→\(b), preview \(pa)→\(pb).") }
        for f in [first, second] {
            let left = try pixel(f, x: 4, y: 160), right = try pixel(f, x: 315, y: 160)
            let bar = try pixel(f, x: 160, y: 20)
            // Content extends to both original crop edges. Letterbox must
            // remain exactly outside the effect's scope.
            guard left.mean > 65, right.mean > 65, bar.maximum <= 10
            else { throw Failure(detail: "Camera shake exposed a crop edge or altered the letterbox.") }
        }
        guard try Data(contentsOf: original) == bytes else { throw Failure(detail: "Camera shake changed original media.") }
        try savePair(baseline: first, graded: second, temporaryDirectory: root,
                     baselineURL: documents.appendingPathComponent("ZXC-shake-left.png"),
                     gradedURL: documents.appendingPathComponent("ZXC-shake-right.png"))
        let sharp = try await frame(decoded, tick: 500)
        let blurReceipt = try await qualifyCameraMotionBlur(project: project, clip: clip, original: original,
                                                            bytes: bytes, sharp: sharp, root: root, documents: documents)
        return "CAMERA_SHAKE_V1: actual decoded MP4 centroid \(a)→\(b), preview \(pa)→\(pb); crop edges covered, black letterbox and source preserved. " + blurReceipt
    }

    private static func qualifyCameraMotionBlur(project: Project, clip: Clip, original: URL, bytes: Data,
                                               sharp: CGImage, root: URL, documents: URL) async throws -> String {
        var blurred = project
        guard let effect = TimedPictureEffect(style: .cameraMotionBlur, intensityPercent: 100, envelope: .steady,
                                              sourceStart: 0, sourceDuration: 1800)
        else { throw Failure(detail: "Invalid camera blur descriptor.") }
        try blurred.setPictureEffect(clipID: clip.id, effect: effect)
        let prepared = try await MediaPipeline.prepare(blurred)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        setExactTime(preview)
        let pre = try await frame(preview, tick: 500)
        let movie = root.appendingPathComponent("camera-blur.mp4")
        try await MediaPipeline.export(prepared, to: movie)
        let decoded = try await frame(generator(movie), tick: 500)
        // The left high-contrast edge of the white square has a large known
        // shutter displacement at tick 500 (about 5.3 source pixels). Width
        // of the decoded intermediate-brightness transition is measured in
        // a central strip; the stationary dark-gray and white interiors
        // must not change.
        func profile(_ image: CGImage) throws -> [Double] {
            let w = 24, h = 8
            guard let part = image.cropping(to:CGRect(x:132,y:156,width:w,height:h))
            else { throw Failure(detail: "No blur sample strip.") }
            var rgb = [UInt8](repeating:0,count:w*h*4)
            let ok = rgb.withUnsafeMutableBytes { raw -> Bool in
                guard let context = CGContext(data:raw.baseAddress,width:w,height:h,bitsPerComponent:8,
                    bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                context.draw(part,in:CGRect(x:0,y:0,width:w,height:h));return true
            }
            guard ok else { throw Failure(detail: "Cannot decode blur profile.") }
            var columns = [Double](repeating:0,count:w)
            for x in 0..<w {
                for y in 0..<h {
                    let i = (y*w+x)*4
                    columns[x] += (Double(rgb[i])+Double(rgb[i+1])+Double(rgb[i+2])) / Double(h*3)
                }
            }
            return columns
        }
        let noBlur = try profile(sharp), trail = try profile(decoded), native = try profile(pre)
        let sharpWidth = noBlur.filter { $0 > 135 && $0 < 235 }.count
        let blurWidth = trail.filter { $0 > 135 && $0 < 235 }.count
        let diff = zip(noBlur,trail).map { abs($0.0-$0.1) }.max() ?? 0
        let parity = zip(trail,native).map { abs($0.0-$0.1) }.max() ?? 0
        let gray = try pixel(decoded,x: 40,y: 160), graySharp = try pixel(sharp,x: 40,y: 160)
        let white = try pixel(decoded,x: 160,y: 160), bar = try pixel(decoded,x: 160,y:20)
        guard blurWidth > sharpWidth, diff >= 15, parity <= 26,
              gray.distance(to:graySharp) <= 12, white.mean >= 220, bar.maximum <= 10,
              try Data(contentsOf:original) == bytes
        else { throw Failure(detail:"Camera blur edge profile sharp \(sharpWidth), blurred \(blurWidth), max delta \(diff), preview error \(parity).") }
        try savePair(baseline:sharp,graded:decoded,temporaryDirectory:root,
                     baselineURL:documents.appendingPathComponent("ZXC-blur-sharp.png"),
                     gradedURL:documents.appendingPathComponent("ZXC-blur-trail.png"))

        // Fixed caption is drawn *after* the native picture graph. A short
        // actual Bold export at two camera phases must retain stable yellow
        // glyph pixels and exact CFR; no caption is sampled by the shutter.
        let audioURL = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at:audioURL) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        var spoken = audio
        spoken.captionCues = [CaptionCue(startTicks:60,durationTicks:480,text:"FIXED")]
        var oneSecond = clip
        oneSecond.sourceDurationTicks = 600
        oneSecond.pictureEffect = effect
        let bed = Clip(assetID:audio.id,sourceDurationTicks:600,track:1)
        let captioned = Project(assets:blurred.assets+[spoken],clips:[oneSecond,bed],canvasWidth:side,canvasHeight:side)
        guard let plan = try CaptionBurnPlan.make(project:captioned,style:.bold)
        else { throw Failure(detail:"Blur caption plan unavailable.") }
        let captionPrepared = try await MediaPipeline.prepare(captioned)
        let captionMovie = root.appendingPathComponent("blur-caption.mp4")
        try await MediaPipeline.export(captionPrepared,to:captionMovie,captionPlan:plan)
        guard try await DebugCaptionBurnSmoke.verifyFrameClock(captionMovie, plan:plan,frameWidth:side,frameHeight:side) == 30
        else { throw Failure(detail:"Blur caption lost exact frame clock.") }
        let textFrames = generator(captionMovie)
        let textA = try yellowCaptionPixels(await frame(textFrames,tick:140))
        let textB = try yellowCaptionPixels(await frame(textFrames,tick:500))
        guard textA >= 50, textB >= 50, abs(textA-textB) <= max(12,Int(Double(max(textA,textB))*0.2))
        else { throw Failure(detail:"Camera blur changed fixed caption glyphs: \(textA)/\(textB).") }
        return "CAMERA_MOTION_BLUR_V1: decoded edge width \(sharpWidth)→\(blurWidth), max trail delta \(diff), preview parity \(parity); static interiors/bar/source preserved; 30/30 captioned frames with fixed glyph counts \(textA)/\(textB). Camera-authored motion only."
    }

    private static func qualifyGradedDip(project: Project, into clipID: UUID,
                                         left: RGB, right: RGB, in root: URL) async throws -> String {
        var dipped = project
        try dipped.setDip(into: clipID, durationTicks: 360)
        guard let dip = try dipped.transitionWindows().first,
              dip.start == 420, dip.cut == 600, dip.end == 780 else {
            throw Failure(detail: "Graded dip fixture did not preserve the exact cut.")
        }
        let prepared = try await MediaPipeline.prepare(dipped)
        let item = prepared.makePlayerItem()
        guard let visual = item.videoComposition,
              let kind = visual.customVideoCompositorClass,
              ObjectIdentifier(kind) == ObjectIdentifier(GradeVideoCompositor.self) else {
            throw Failure(detail: "Graded dip did not use the actual custom compositor.")
        }
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = visual; setExactTime(preview)
        defer { preview.cancelAllCGImageGeneration() }
        let output = root.appendingPathComponent("graded-dip.mp4")
        try await MediaPipeline.export(prepared, to: output)
        let decoded = generator(output)
        defer { decoded.cancelAllCGImageGeneration() }
        for (tick, y, reference) in [(Int64(520), side / 4, left), (680, side / 2, right)] {
            let a = try await frame(preview, tick: tick)
            let b = try await frame(decoded, tick: tick)
            let p = try pixel(a, x: side / 2, y: y)
            let q = try pixel(b, x: side / 2, y: y)
            guard p.mean > 15, p.mean < reference.mean - 10,
                  q.distance(to: p) <= 16 else {
                throw Failure(detail: "Graded dip lost its intermediate opacity or native preview/export parity at \(tick): \(p.description) / \(q.description).")
            }
        }
        for image in [try await frame(preview, tick: 600), try await frame(decoded, tick: 600)] {
            for y in [side / 4, side / 2, side * 3 / 4] {
                guard try pixel(image, x: side / 2, y: y).maximum <= 12 else {
                    throw Failure(detail: "Graded dip did not reach black at the actual cut.")
                }
            }
        }
        // At the cut the caption is laid OVER the blackened graded picture.
        // Only the diagnostic audio asset owns the source-timed test cue.
        guard let audioIndex = dipped.assets.firstIndex(where: { $0.kind == .audio }) else {
            throw Failure(detail: "Graded dip diagnostic audio missing.")
        }
        dipped.assets[audioIndex].captionCues = [CaptionCue(startTicks: 540, durationTicks: 120, text: "DIP CHECK")]
        guard let plan = try CaptionBurnPlan.make(project: dipped, style: .bold) else {
            throw Failure(detail: "Graded dip caption plan missing.")
        }
        let burned = root.appendingPathComponent("graded-dip-captioned.mp4")
        try await MediaPipeline.export(prepared, to: burned, captionPlan: plan)
        guard try await DebugCaptionBurnSmoke.verifyFrameClock(burned, plan: plan,
                    frameWidth: side, frameHeight: side) == 90 else {
            throw Failure(detail: "Graded dip caption did not decode all 90 exact frames.")
        }
        let burnedDecoder = generator(burned)
        defer { burnedDecoder.cancelAllCGImageGeneration() }
        let cut = try await frame(burnedDecoder, tick: 600)
        guard try pixel(cut, x: side / 2, y: side / 4).maximum <= 12,
              try yellowCaptionPixels(cut) >= 50 else {
            throw Failure(detail: "The dip incorrectly darkened the later caption overlay.")
        }
        let before = try await AudioEvidence.samples(url: output, start: 0, duration: 3)
        let after = try await AudioEvidence.samples(url: burned, start: 0, duration: 3)
        guard before.count == 12, after.count == 12,
              before.contains(where: { ($0.audioRMS ?? 0) > 0.1 }),
              zip(before, after).allSatisfy({ pair in
                  guard let x = pair.0.audioRMS, let y = pair.1.audioRMS else { return false }
                  return abs(x - y) <= 0.05 && abs(pair.0.time - pair.1.time) < 0.002
              }) else { throw Failure(detail: "Graded dip or caption changed actual audio timing/energy.") }
        return "Actual graded dip: 90/90 exact decoded frames, intermediate opacity, black cut, preview/export parity, colored caption over black, audio preserved."
    }

    private static func qualifyGradedCaption(picture: MediaAsset, clip: Clip, audio: MediaAsset,
                                              referenceTop: RGB, in root: URL) async throws -> String {
        let unit = Int64(Project.timescale)
        // A still cannot own source speech captions. Associate this invented
        // caption with the diagnostic audio lane, as ordinary project edits do.
        var captionedAudio = audio
        captionedAudio.captionCues = [
            CaptionCue(startTicks: 120, durationTicks: 360, text: "GRADE CHECK")
        ]
        let bed = Clip(assetID: audio.id, sourceDurationTicks: unit, track: 1)
        let project = Project(assets: [picture, captionedAudio], clips: [clip, bed],
                              canvasWidth: side, canvasHeight: side)
        guard let plan = try CaptionBurnPlan.make(project: project, style: .bold),
              plan.durationTicks == unit, plan.intervals.count == 1,
              plan.intervals.first?.startTicks == 120,
              plan.intervals.first?.endTicks == 480 else {
            throw Failure(detail: "One-second grade+caption integration plan did not preserve the synthetic cue.")
        }
        let prepared = try await MediaPipeline.prepare(project)
        guard let kind = prepared.makePlayerItem().videoComposition?.customVideoCompositorClass,
              ObjectIdentifier(kind) == ObjectIdentifier(GradeVideoCompositor.self) else {
            throw Failure(detail: "Grade+caption export fixture did not prepare a graded graph.")
        }
        let output = root.appendingPathComponent("graded-captioned.mp4")
        try await MediaPipeline.export(prepared, to: output, captionPlan: plan)
        guard try await DebugCaptionBurnSmoke.verifyFrameClock(output, plan: plan,
                    frameWidth: side, frameHeight: side) == 30 else {
            throw Failure(detail: "Graded still caption did not decode all 30 exact frames.")
        }
        let asset = AVURLAsset(url: output, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        guard duration.isNumeric, abs(duration.seconds - 1) <= 0.1,
              try await asset.loadTracks(withMediaType: .video).count == 1,
              try await asset.loadTracks(withMediaType: .audio).count == 1 else {
            throw Failure(detail: "Grade+caption streaming MP4 lost its exact short timeline or audio/video tracks.")
        }
        let evidence = try await AudioEvidence.samples(url: output, start: 0, duration: 1)
        guard evidence.contains(where: { ($0.audioRMS ?? 0) > 0.10 }) else {
            throw Failure(detail: "Grade+caption streaming export lost actual diagnostic audio.")
        }
        let decoder = generator(output)
        defer { decoder.cancelAllCGImageGeneration() }
        let visible = try await frame(decoder, tick: 300)
        let beforeCue = try await frame(decoder, tick: 60)
        let top = try pixel(visible, x: side / 2, y: side / 4)
        guard top.spread <= 8, top.distance(to: referenceTop) <= 16,
              try yellowCaptionPixels(visible) >= 50,
              try yellowCaptionPixels(beforeCue) <= 4,
              prepared.makePlayerItem().videoComposition?.animationTool == nil else {
            throw Failure(detail: "Grade+caption streaming lost grayscale picture/colored overlay ordering, leaked a caption, or contaminated the preview.")
        }
        return "One-second Bold caption stream: 30/30 exact decoded frames, actual grayscale picture under colored caption and audio verified."
    }

    // Bold uses yellow font over its dark panel. Grayscale source alone
    // cannot satisfy this high-chroma predicate. Count actual decoded pixels
    // in the lower caption area and compare against a real cue-free frame.
    private static func yellowCaptionPixels(_ image: CGImage) throws -> Int {
        guard let crop = image.cropping(to: CGRect(x: 0, y: side / 2, width: side, height: side / 2)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw Failure(detail: "Could not read the actual grade+caption encoded lower region.")
        }
        var rgba = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: crop.width, height: crop.height,
                    bitsPerComponent: 8, bytesPerRow: crop.width * 4, space: space,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return true
        }
        guard drawn else { throw Failure(detail: "Could not rasterize the actual grade+caption lower region.") }
        var count = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let r = Int(rgba[i]), g = Int(rgba[i + 1]), b = Int(rgba[i + 2])
            if r > 140, g > 120, min(r, g) > b + 45 { count += 1 }
        }
        return count
    }

    private static func fixture(to url: URL) throws {
        // Both dimensions are multiples of 16: the generated H.264 still
        // proxy should keep a full, uncropped encoded clean aperture.
        let w = 320, h = 192
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Could not create synthetic SDR grade image.") }
        context.setFillColor(red: 0.52, green: 0.07, blue: 0.08, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: h))
        context.setFillColor(red: 0.07, green: 0.70, blue: 0.12, alpha: 1)
        context.fill(CGRect(x: 160, y: 0, width: 160, height: h))
        context.setFillColor(red: 0.05, green: 0.10, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: h))
        context.fill(CGRect(x: 304, y: 0, width: 16, height: h))
        context.setFillColor(red: 0.32, green: 0.32, blue: 0.32, alpha: 1)
        context.fill(CGRect(x: 132, y: 76, width: 56, height: 40))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL,
                        UTType.png.identifier as CFString, 1, nil)
        else { throw Failure(detail: "Could not prepare synthetic color fixture.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(detail: "Color fixture PNG write failed.") }
    }

    private static func generator(_ url: URL) -> AVAssetImageGenerator {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        setExactTime(generator)
        return generator
    }

    private static func setExactTime(_ generator: AVAssetImageGenerator) {
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
    }

    private static func frame(_ generator: AVAssetImageGenerator, tick: Int64) async throws -> CGImage {
        try Task.checkCancellation()
        let requested = CMTime(value: tick, timescale: Project.timescale)
        let result = try await withTaskCancellationHandler(operation: {
            try await generator.image(at: requested)
        }, onCancel: { generator.cancelAllCGImageGeneration() })
        try Task.checkCancellation()
        guard result.actualTime.isNumeric, abs(result.actualTime.seconds - requested.seconds) < 0.002,
              result.image.width == side, result.image.height == side else {
            throw Failure(detail: "Actual preview/encoded frame did not match the exact time or graded canvas size: requested \(requested.seconds)s, delivered \(result.actualTime.seconds)s, \(result.image.width)×\(result.image.height).")
        }
        return result.image
    }

    /// AVAssetExportSession can encode a completely static still as a sparse
    /// presentation sample. The native log showed a valid request for 2.5s
    /// decoding PTS 2.0s. Check actual sample duration for coverage; do not
    /// accept a nearest frame from another clip or a real timing gap.
    /// This helper is ONLY for the explicitly static third diagnostic still.
    /// All graded, moving, transition and caption checks retain exact times.
    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> RGB {
        // Small interior patch averages resist codec/chroma rounding without
        // hiding color-channel separation or a misplaced layout.
        guard let patch = image.cropping(to: CGRect(x: x - 3, y: y - 3, width: 7, height: 7)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw Failure(detail: "Could not crop encoded verification pixels.")
        }
        let count = patch.width * patch.height
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: patch.width, height: patch.height,
                                          bitsPerComponent: 8, bytesPerRow: patch.width * 4, space: space,
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                              CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.draw(patch, in: CGRect(x: 0, y: 0, width: patch.width, height: patch.height))
            return true
        }
        guard drawn else { throw Failure(detail: "Could not convert verification pixels to encoded sRGB.") }
        var r = 0, g = 0, b = 0
        for i in stride(from: 0, to: rgba.count, by: 4) {
            r += Int(rgba[i]); g += Int(rgba[i + 1]); b += Int(rgba[i + 2])
        }
        return RGB(r: Double(r) / Double(count), g: Double(g) / Double(count), b: Double(b) / Double(count))
    }

    private static func isRed(_ p: RGB) -> Bool { p.r > 90 && p.r > p.g + 45 && p.r > p.b + 45 }
    private static func isGreen(_ p: RGB) -> Bool { p.g > 110 && p.g > p.r + 50 && p.g > p.b + 50 }

    private static func linear(_ value: Double) -> Double {
        let v = min(1, max(0, value / 255))
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }
    private static func encode(_ value: Double) -> Double {
        let v = min(1, max(0, value))
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
    }
    private static func luminance(_ p: RGB) -> Double {
        0.2126 * linear(p.r) + 0.7152 * linear(p.g) + 0.0722 * linear(p.b)
    }
    private static func exposed(_ v: Double) -> Double { encode(linear(v) * 2) * 255 }

    private static func savePair(baseline: CGImage, graded: CGImage, temporaryDirectory: URL,
                                 baselineURL: URL, gradedURL: URL) throws {
        let original = try png(baseline, scratch: temporaryDirectory.appendingPathComponent("verified-neutral.png"))
        let result = try png(graded, scratch: temporaryDirectory.appendingPathComponent("verified-grade.png"))
        try Task.checkCancellation()
        do {
            try original.write(to: baselineURL, options: .atomic)
            try result.write(to: gradedURL, options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: baselineURL)
            try? FileManager.default.removeItem(at: gradedURL)
            throw error
        }
    }

    private static func png(_ image: CGImage, scratch: URL) throws -> Data {
        guard image.width == side, image.height == side,
              let writer = CGImageDestinationCreateWithURL(scratch as CFURL,
                            UTType.png.identifier as CFString, 1, nil) else {
            throw Failure(detail: "Could not prepare a verified decoded grade PNG.")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer),
              let source = CGImageSourceCreateWithURL(scratch as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
              decoded.width == side, decoded.height == side else {
            throw Failure(detail: "Could not re-open verified grade PNG.")
        }
        let data = try Data(contentsOf: scratch)
        guard !data.isEmpty, data.count <= 2 * 1_024 * 1_024 else {
            throw Failure(detail: "Decoded grade artifact exceeded its byte limit.")
        }
        return data
    }
}
#endif
