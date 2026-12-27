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
        // A neutral clip in the custom graph uses exactly the same source
        // and layout as the first clip. Measure this independently so a
        // transfer-function mismatch is distinguishable from grade math.
        let customNeutral = try await heldStillFrame(resultGenerator, url: gradeURL, tick: 1_500, clipStart: 1_200, clipEnd: 1_800)
        let customTop = try pixel(customNeutral, x: side / 2, y: side / 4)
        let customBottom = try pixel(customNeutral, x: side / 2, y: side * 3 / 4)
        let previewNeutral = try await frame(preview, tick: 1_200)
        let customPreviewTop = try pixel(previewNeutral, x: side / 2, y: side / 4)
        let customPreviewBottom = try pixel(previewNeutral, x: side / 2, y: side * 3 / 4)
        let expectedTop = encode(luminance(beforeTop)) * 255
        let expectedBottom = encode(luminance(beforeBottom)) * 255
        guard isGreen(beforeTop), isRed(beforeBottom),
              afterTop.spread <= 8, afterBottom.spread <= 8,
              abs(afterTop.mean - expectedTop) <= 16,
              abs(afterBottom.mean - expectedBottom) <= 16,
              afterTop.mean - afterBottom.mean >= 40 else {
            throw Failure(detail: "Saturation-zero export did not preserve the real MultiView geometry or luminance: neutral top \(beforeTop.description), bottom \(beforeBottom.description); graded top \(afterTop.description), bottom \(afterBottom.description); expected \(expectedTop)/\(expectedBottom); custom neutral encoded \(customTop.description)/\(customBottom.description); custom neutral preview \(customPreviewTop.description)/\(customPreviewBottom.description); custom neutral predicted grayscale \(encode(luminance(customTop)) * 255)/\(encode(luminance(customBottom)) * 255).")
        }
        let previewTop = try pixel(previewGray, x: side / 2, y: side / 4)
        let previewBottom = try pixel(previewGray, x: side / 2, y: side * 3 / 4)
        guard previewTop.spread <= 8, previewBottom.spread <= 8,
              previewTop.distance(to: afterTop) <= 14, previewBottom.distance(to: afterBottom) <= 14 else {
            throw Failure(detail: "Actual preview-composition grayscale frame disagreed with the decoded graded MP4.")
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
        let neutralAdjacent = try await heldStillFrame(referenceGenerator, url: neutralURL, tick: 1_500, clipStart: 1_200, clipEnd: 1_800)
        let gradedAdjacent = customNeutral
        let neutralAdjacentTop = try pixel(neutralAdjacent, x: side / 2, y: side / 4)
        let neutralAdjacentBottom = try pixel(neutralAdjacent, x: side / 2, y: side * 3 / 4)
        let adjacentTop = try pixel(gradedAdjacent, x: side / 2, y: side / 4)
        let adjacentBottom = try pixel(gradedAdjacent, x: side / 2, y: side * 3 / 4)
        guard isGreen(adjacentTop), isRed(adjacentBottom),
              adjacentTop.distance(to: neutralAdjacentTop) <= 14,
              adjacentBottom.distance(to: neutralAdjacentBottom) <= 14 else {
            throw Failure(detail: "Grade leaked into an adjacent neutral clip or changed its MultiView placement.")
        }

        // The parallel project update introduced picture-only dips. The
        // custom grade path must not silently discard the same transition.
        let dipReceipt = try await qualifyGradedDip(project: graded, into: second.id,
                                                    left: afterTop, right: resultGray, in: root)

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
        return String(format: "Native color grade: neutral compositor bypass, actual preview custom compositor, 3s 320×320 MP4s with matching decoded diagnostic audio. MultiView green/red %@/%@ → grayscale %@/%@; exposure +1 stop gray %@ → %@ (linear-SDR predicted %@). Black letterbox, explicit inside crop, adjacent ungraded clip, preview/export agreement and original bytes verified. %@ Same-time decoded PNGs in Documents. Graded export %.3f ms. Synthetic-only, no device performance claim.",
                      beforeTop.description, beforeBottom.description, afterTop.description, afterBottom.description,
                      baselineGray.description, resultGray.description, expectedExposure.description, captionReceipt + " " + dipReceipt, exportMS)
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
        return "Actual graded dip: intermediate opacity, black cut, preview/export parity, colored caption over black, audio preserved."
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
        return "One-second Bold caption stream: actual grayscale picture under colored caption and audio verified."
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
    private static func heldStillFrame(_ generator: AVAssetImageGenerator, url: URL,
                                       tick requestedTick: Int64, clipStart: Int64,
                                       clipEnd: Int64) async throws -> CGImage {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let requested = CMTime(value: requestedTick, timescale: Project.timescale)
        let lower = CMTime(value: clipStart, timescale: Project.timescale)
        let upper = CMTime(value: clipEnd, timescale: Project.timescale)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first, lower <= requested, requested < upper
        else { throw Failure(detail: "Invalid still-coverage diagnostic.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { throw Failure(detail: "Cannot read encoded still presentation intervals.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure(detail: "Cannot start still interval reader.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var selected: CMTime?
        var count = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            count += 1
            guard count <= 200 else { throw Failure(detail: "Unexpected sample count for 3s diagnostic.") }
            let start = CMSampleBufferGetPresentationTimeStamp(sample)
            let duration = CMSampleBufferGetDuration(sample)
            guard start.isNumeric, duration.isNumeric, duration > .zero else {
                throw Failure(detail: "Encoded still sample has no valid presentation interval.")
            }
            if lower <= start, start <= requested, requested < start + duration,
               start + duration <= upper, selected == nil || start > selected! {
                selected = start
            }
        }
        guard reader.status == .completed, let selected else {
            throw Failure(detail: "Encoded still has no verified sample covering \(requested.seconds)s within its own clip.")
        }
        let onGrid = CMTimeConvertScale(selected, timescale: Project.timescale, method: .roundTowardZero)
        guard CMTimeCompare(onGrid, selected) == 0 else {
            throw Failure(detail: "Encoded still presentation timestamp is not on the project clock.")
        }
        return try await frame(generator, tick: onGrid.value)
    }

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
