// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import EditingCore
import Vision

/// Native encoded-video qualification on disposable local synthetic media.
/// Uses invented caption labels, not speech, external recordings or music.
/// Verifies the actual MP4 frames rather than trusting a successful export
/// callback or an attached-but-invisible Core Animation tool.
@MainActor
enum DebugCaptionBurnSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private struct Difference {
        let mean: Double
        let strongFraction: Double
    }

    private struct Probe {
        let tick: Int64
        let words: Set<String>
    }

    private static let width = 640
    private static let height = 360
    private static let alpha: Set<String> = ["ALPHA", "SIGNAL"]
    private static let bravo: Set<String> = ["BRAVO", "CHECK"]
    private static let vocabulary = alpha.union(bravo)

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let documents = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                   appropriateFor: nil, create: true)
        let artifactURL = documents.appendingPathComponent("ZXC-captioned-frame.png")
        // A failed new run must not expose an older success artifact.
        if fm.fileExists(atPath: artifactURL.path) { try fm.removeItem(at: artifactURL) }
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-caption-burn-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let videoURL = try await DemoFixture.make()
        defer { try? fm.removeItem(at: videoURL) }
        let audioURL = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: audioURL) }
        let video = try await MediaPipeline.importFile(videoURL)
        defer { try? MediaPipeline.discardUncommittedImport(video) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        guard video.kind == .video, audio.kind == .audio else {
            throw Failure(detail: "Caption burn fixture did not import its original silent video and diagnostic audio.")
        }
        let originalVideoURL = try MediaPipeline.mediaURL(for: video)
        let originalAudioURL = try MediaPipeline.mediaURL(for: audio)
        let originalVideoBytes = try Data(contentsOf: originalVideoURL)
        let originalAudioBytes = try Data(contentsOf: originalAudioURL)

        let unit = Int64(Project.timescale)
        var captionedVideo = video
        var captionedAudio = audio
        // Both absolute source cues are 1.8–3.2s. The picture source is
        // trimmed to 1–3.8s; the audio source is trimmed to .5–5.7s and starts
        // at .2s on a separate lane. Its text overlaps the picture caption
        // at timeline 1.5–2.2s. Duplicating the picture creates a second
        // ALPHA appearance at timeline 3.6–5.0s without rewriting cues.
        captionedVideo.captionCues = [
            CaptionCue(startTicks: 1_080, durationTicks: 840, text: "ALPHA SIGNAL")
        ]
        captionedAudio.captionCues = [
            CaptionCue(startTicks: 1_080, durationTicks: 840, text: "BRAVO CHECK")
        ]
        let picture = Clip(assetID: captionedVideo.id, sourceStartTicks: unit,
                           sourceDurationTicks: 1_680, track: 0)
        let bed = Clip(assetID: captionedAudio.id, sourceStartTicks: 300,
                       sourceDurationTicks: 3_120, timelineStartTicks: 120, track: 1)
        var project = Project(assets: [captionedVideo, captionedAudio], clips: [picture, bed],
                              canvasWidth: width, canvasHeight: height)
        try project.validate()
        _ = try project.duplicate(clipID: picture.id)
        try project.validate()
        guard let plan = try CaptionBurnPlan.make(project: project, style: .classic),
              plan.durationTicks == 3_360,
              plan.intervals.map(\.startTicks) == [480, 900, 1_320, 2_160],
              plan.intervals.map(\.endTicks) == [900, 1_320, 1_740, 3_000],
              plan.intervals.map(\.text) == ["ALPHA SIGNAL", "ALPHA SIGNAL\nBRAVO CHECK",
                                            "BRAVO CHECK", "ALPHA SIGNAL"] else {
            throw Failure(detail: "Caption burn plan did not preserve the exact trimmed, overlapped and duplicated source timeline.")
        }

        let prepared = try await MediaPipeline.prepare(project)
        guard let previewBefore = prepared.makePlayerItem().videoComposition,
              previewBefore.animationTool == nil,
              previewBefore.renderSize.width == CGFloat(width),
              previewBefore.renderSize.height == CGFloat(height) else {
            throw Failure(detail: "Prepared clean playback was already contaminated by burn-in animation.")
        }
        let baselineURL = root.appendingPathComponent("clean-before.mp4")
        let burnURL = root.appendingPathComponent("captions.mp4")
        let cleanAfterURL = root.appendingPathComponent("clean-after.mp4")
        DebugHighlightSmoke.stage("caption burn: clean baseline export")
        try await MediaPipeline.export(prepared, to: baselineURL)
        DebugHighlightSmoke.stage("caption burn: captioned export")
        let exportStarted = ProcessInfo.processInfo.systemUptime
        try await MediaPipeline.export(prepared, to: burnURL, captionPlan: plan)
        let exportMS = (ProcessInfo.processInfo.systemUptime - exportStarted) * 1_000
        // This is the SAME prepared preview object after burn-in. A renderer
        // that mutates its animation tool would contaminate this clean export.
        guard let previewAfter = prepared.makePlayerItem().videoComposition,
              previewAfter.animationTool == nil,
              previewBefore.animationTool == nil,
              previewAfter.renderSize == previewBefore.renderSize else {
            throw Failure(detail: "Burn-in modified the live clean preview composition.")
        }
        DebugHighlightSmoke.stage("caption burn: clean export after captioned export")
        try await MediaPipeline.export(prepared, to: cleanAfterURL)

        DebugHighlightSmoke.stage("caption burn: media duration and audio verification")
        for file in [baselineURL, burnURL, cleanAfterURL] {
            let encoded = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let duration = try await encoded.load(.duration)
            let videoTracks = try await encoded.loadTracks(withMediaType: .video)
            let audioTracks = try await encoded.loadTracks(withMediaType: .audio)
            guard duration.isNumeric, duration.seconds.isFinite,
                  abs(duration.seconds - 5.6) <= 0.1, videoTracks.count == 1, !audioTracks.isEmpty
            else { throw Failure(detail: "A real encoded caption/clean MP4 lost its timeline duration, picture or sound track.") }
            // The input is a diagnostic pulse train, not a stereo-silent
            // placeholder. Confirm there is actually decoded sound in each
            // output, not merely an empty audio track declaration.
            let evidence = try await AudioEvidence.samples(url: file, start: 0, duration: 5)
            guard evidence.contains(where: { ($0.audioRMS ?? 0) > 0.08 }) else {
                throw Failure(detail: "A caption/clean MP4 lost its actual diagnostic audio energy.")
            }
        }

        DebugHighlightSmoke.stage("caption burn: independent decoded frame clock")
        let decodedFrameCount = try await verifyFrameClock(burnURL, plan: plan, frameWidth: width, frameHeight: height)
        DebugHighlightSmoke.stage("caption burn: frame probes and Vision OCR")
        let base = generator(for: baselineURL)
        let burned = generator(for: burnURL)
        let clean = generator(for: cleanAfterURL)
        defer {
            base.cancelAllCGImageGeneration()
            burned.cancelAllCGImageGeneration()
            clean.cancelAllCGImageGeneration()
        }

        // All points are on the actual 30fps grid and well within their
        // corresponding half-open caption or gap intervals.
        let probes = [
            Probe(tick: 180, words: []),                // before
            Probe(tick: 600, words: alpha),             // ALPHA
            Probe(tick: 1_080, words: alpha.union(bravo)), // both
            Probe(tick: 1_500, words: bravo),           // BRAVO
            Probe(tick: 1_980, words: []),              // gap after overlap
            Probe(tick: 2_460, words: alpha),           // duplicated ALPHA
            Probe(tick: 3_240, words: [])               // after all captions
        ]
        let lower = CGRect(x: 0, y: height / 2, width: width, height: height / 2)
        let upper = CGRect(x: 0, y: 0, width: width, height: height / 2)
        var firstGapBase: CGImage?
        var firstGapBurn: CGImage?
        var lastGapBase: CGImage?
        var lastGapBurn: CGImage?
        var verifiedOverlap: CGImage?
        var observations: [String] = []

        for probe in probes {
            try Task.checkCancellation()
            let reference = try await frame(base, tick: probe.tick)
            let overlay = try await frame(burned, tick: probe.tick)
            let reexport = try await frame(clean, tick: probe.tick)
            let upperNoise = try difference(reference, reexport, region: upper)
            let lowerNoise = try difference(reference, reexport, region: lower)
            let upperDelta = try difference(reference, overlay, region: upper)
            let lowerDelta = try difference(reference, overlay, region: lower)

            // Matched clean-before/clean-after exports set a codec-noise
            // control, but hard bounds prevent a contaminated clean export
            // from relaxing the overlay assertions without limit.
            guard upperNoise.mean <= 2.0, upperNoise.strongFraction <= 0.006,
                  lowerNoise.mean <= 2.0, lowerNoise.strongFraction <= 0.006,
                  upperDelta.mean <= max(2.0, upperNoise.mean + 1.0),
                  upperDelta.strongFraction <= max(0.006, upperNoise.strongFraction + 0.003) else {
                throw Failure(detail: "Upper non-caption region or clean re-export differed beyond codec tolerance at tick \(probe.tick).")
            }
            if probe.words.isEmpty {
                guard lowerDelta.mean <= max(2.0, lowerNoise.mean + 1.0),
                      lowerDelta.strongFraction <= max(0.005, lowerNoise.strongFraction + 0.003) else {
                    throw Failure(detail: "Burned caption leaked into an expected gap at tick \(probe.tick).")
                }
                if firstGapBase == nil { firstGapBase = reference; firstGapBurn = overlay }
                lastGapBase = reference; lastGapBurn = overlay
            } else {
                // Both a measurable color-energy change and a substantial
                // number of high-contrast changed pixels must be present in
                // the lower caption region. Text identity is checked by OCR
                // below, so unrelated visual noise is not enough to pass.
                guard lowerDelta.mean >= max(0.3, lowerNoise.mean + 0.18),
                      lowerDelta.strongFraction >= max(0.0015, lowerNoise.strongFraction * 2 + 0.001) else {
                    throw Failure(detail: "No material visible burned caption at tick \(probe.tick); lower mean \(lowerDelta.mean), strong fraction \(lowerDelta.strongFraction).")
                }
            }

            // Actual OCR of the decoded, bottom-cropped MP4 frames. The
            // original demo contains HUD text, so only check the unique
            // synthetic vocabulary, exactly for each probe's active set.
            let words = try readCaptionWords(overlay)
            guard words == probe.words else {
                throw Failure(detail: "Encoded frame OCR at tick \(probe.tick) found \(words.sorted()) instead of \(probe.words.sorted()).")
            }
            // Retain one bounded actual decoded MP4 frame for the artifact.
            // Saving it is deferred until every independent assertion passes.
            if probe.tick == 1_080 { verifiedOverlap = overlay }
            observations.append(String(format: "%.2fs %@ lower Δ%.3f high-contrast %.3f%%",
                Double(probe.tick) / Double(unit), words.sorted().joined(separator: "+"),
                lowerDelta.mean, lowerDelta.strongFraction * 100))
        }

        // OCR also confirms that both the initial clean baseline and the
        // clean re-export remain caption-free at a known overlapped time.
        let cleanReference = try await frame(base, tick: 1_080)
        let cleanAgain = try await frame(clean, tick: 1_080)
        guard try readCaptionWords(cleanReference).isEmpty,
              try readCaptionWords(cleanAgain).isEmpty else {
            throw Failure(detail: "The clean MP4 path contained a burned caption.")
        }
        guard let firstGapBase, let firstGapBurn, let lastGapBase, let lastGapBurn else {
            throw Failure(detail: "No decoded gap frames were available for the motion control.")
        }
        let baseMotion = try difference(firstGapBase, lastGapBase, region: lower)
        let burnMotion = try difference(firstGapBurn, lastGapBurn, region: lower)
        guard baseMotion.strongFraction > 0.004,
              burnMotion.strongFraction >= baseMotion.strongFraction * 0.65 else {
            throw Failure(detail: "The synthetic background should still move between decoded gap frames; burn export may have stuck video frames.")
        }
        guard try Data(contentsOf: originalVideoURL) == originalVideoBytes,
              try Data(contentsOf: originalAudioURL) == originalAudioBytes,
              project.assets.map(\.id) == [video.id, audio.id] else {
            throw Failure(detail: "Caption export changed the imported original media or asset identities.")
        }
        try Task.checkCancellation()
        guard let verifiedOverlap else {
            throw Failure(detail: "No verified decoded overlap frame was retained.")
        }
        DebugHighlightSmoke.stage("caption burn: verified decoded PNG artifact")
        try saveDecodedPNG(verifiedOverlap, temporaryDirectory: root, destination: artifactURL)
        let dynamicReceipt = try await DynamicCaptionQualification.run()
        return String(format: "Native caption MP4: 5.6s moving 640×360 with diagnostic audio and %d independently decoded exact-frame timestamps. 4 exact trimmed/overlap/duplicate intervals; decoded OCR verifies 7 on/off probes (%@). Upper unchanged within codec tolerance, moving gaps preserved, same PreparedMedia clean before/after, originals byte-identical. Actual verified overlap frame saved as ZXC-captioned-frame.png. Burn export %.3f ms. Synthetic labels only; no Speech recognition/device performance claim.",
                      decodedFrameCount, observations.joined(separator: "; "), exportMS) + " | " + dynamicReceipt
    }

    /// The streaming writer must not omit, duplicate, or shift encoded
    /// pictures. An entirely separate native reader decodes the final MP4
    /// rather than counting buffers submitted by the renderer. H.264
    /// decoding may reorder samples, so compare sorted presentation ticks.
    static func verifyFrameClock(_ url: URL, plan: CaptionBurnPlan,
                                 frameWidth: Int, frameHeight: Int) async throws -> Int {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let source = try await asset.loadTracks(withMediaType: .video).first else {
            throw Failure(detail: "No encoded video track for independent frame-timestamp verification.")
        }
        let step = CaptionBurnPlan.frameTicks
        // This synthetic fixture is deliberately exactly frame-aligned.
        guard step > 0, plan.durationTicks > 0, plan.durationTicks % step == 0 else {
            throw Failure(detail: "Frame-clock fixture no longer has a complete 30fps grid.")
        }
        let expected = Int(plan.durationTicks / step)
        guard expected > 0, expected <= 300 else {
            throw Failure(detail: "Frame-clock fixture exceeded its bounded diagnostic duration.")
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: source, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure(detail: "Could not attach the independent native video decoder.") }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? Failure(detail: "Could not start independent frame decoding.")
        }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var actual: [Int64] = []
        actual.reserveCapacity(expected)
        while true {
            try Task.checkCancellation()
            // Release each decoder-owned buffer before requesting the next;
            // the diagnostic retains only 168 scalar presentation ticks.
            let value: Int64? = try autoreleasepool {
                guard let sample = output.copyNextSampleBuffer() else { return nil }
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let converted = CMTimeConvertScale(pts, timescale: Project.timescale, method: .roundTowardZero)
                guard CMSampleBufferGetNumSamples(sample) == 1,
                      CMSampleBufferDataIsReady(sample),
                      let image = CMSampleBufferGetImageBuffer(sample),
                      CVPixelBufferGetWidth(image) == frameWidth,
                      CVPixelBufferGetHeight(image) == frameHeight,
                      pts.isNumeric, converted.isNumeric, CMTimeCompare(pts, converted) == 0,
                      converted.value >= 0, converted.value < plan.durationTicks
                else { throw Failure(detail: "Independent decoder returned an unexpected video frame size or presentation timestamp.") }
                return converted.value
            }
            guard let value else { break }
            actual.append(value)
            guard actual.count <= expected else {
                throw Failure(detail: "Streaming export contains more actual decoded frames than its exact 30fps plan.")
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else {
            throw reader.error ?? Failure(detail: "Independent encoded-frame decoding did not complete.")
        }
        let exact = (0..<expected).map { Int64($0) * step }
        guard actual.sorted() == exact else {
            throw Failure(detail: "Streaming export dropped, duplicated or shifted decoded presentation frames (count \(actual.count), expected \(expected)).")
        }
        return actual.count
    }

    private static func saveDecodedPNG(_ image: CGImage, temporaryDirectory: URL,
                                       destination: URL) throws {
        guard image.width == width, image.height == height else {
            throw Failure(detail: "Verified synthetic overlap frame has the wrong artifact dimensions.")
        }
        let scratch = temporaryDirectory.appendingPathComponent("verified-encoded-frame.png")
        guard let writer = CGImageDestinationCreateWithURL(scratch as CFURL,
                        UTType.png.identifier as CFString, 1, nil) else {
            throw Failure(detail: "Could not prepare the verified decoded frame PNG.")
        }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer),
              let source = CGImageSourceCreateWithURL(scratch as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              let verified = CGImageSourceCreateImageAtIndex(source, 0, nil),
              verified.width == width, verified.height == height else {
            throw Failure(detail: "Could not write or re-open the verified decoded frame PNG.")
        }
        let data = try Data(contentsOf: scratch)
        guard !data.isEmpty, data.count <= 2 * 1_024 * 1_024 else {
            throw Failure(detail: "Synthetic decoded-frame artifact exceeded its byte limit.")
        }
        try Task.checkCancellation()
        try data.write(to: destination, options: .atomic)
    }

    private static func generator(for url: URL) -> AVAssetImageGenerator {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    private static func frame(_ generator: AVAssetImageGenerator, tick: Int64) async throws -> CGImage {
        try Task.checkCancellation()
        let requested = CMTime(value: tick, timescale: Project.timescale)
        let actual = try await withTaskCancellationHandler(operation: {
            try await generator.image(at: requested)
        }, onCancel: { generator.cancelAllCGImageGeneration() })
        try Task.checkCancellation()
        guard actual.actualTime.isNumeric, actual.actualTime.seconds.isFinite,
              abs(actual.actualTime.seconds - requested.seconds) < 0.002,
              actual.image.width == width, actual.image.height == height
        else { throw Failure(detail: "Decoded encoded-frame time or canvas did not match the requested presentation frame.") }
        return actual.image
    }

    private static func pixels(_ image: CGImage, region: CGRect) throws -> [UInt8] {
        guard let crop = image.cropping(to: region), crop.width > 0, crop.height > 0
        else { throw Failure(detail: "Could not crop encoded verification pixels.") }
        var rgba = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
        let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: crop.width, height: crop.height,
                bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                    CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.setBlendMode(.copy)
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return true
        }
        guard drawn else { throw Failure(detail: "Could not rasterize encoded verification pixels.") }
        return rgba
    }

    private static func difference(_ first: CGImage, _ second: CGImage, region: CGRect) throws -> Difference {
        let a = try pixels(first, region: region), b = try pixels(second, region: region)
        guard a.count == b.count, !a.isEmpty else { throw Failure(detail: "Incompatible encoded frame pixels.") }
        var sum = 0, strong = 0
        for i in stride(from: 0, to: a.count, by: 4) {
            let delta = max(abs(Int(a[i]) - Int(b[i])),
                            abs(Int(a[i + 1]) - Int(b[i + 1])),
                            abs(Int(a[i + 2]) - Int(b[i + 2])))
            sum += delta
            if delta >= 28 { strong += 1 }
        }
        let count = Double(a.count / 4)
        return Difference(mean: Double(sum) / count, strongFraction: Double(strong) / count)
    }

    private static func readCaptionWords(_ image: CGImage) throws -> Set<String> {
        try Task.checkCancellation()
        // The caption-safe region occupies the bottom half. Crop and enlarge
        // for reliable native text recognition without inventing image detail.
        guard let crop = image.cropping(to: CGRect(x: 0, y: image.height / 2,
                                                     width: image.width, height: image.height / 2)),
              let context = CGContext(data: nil, width: crop.width * 3, height: crop.height * 3,
                  bitsPerComponent: 8, bytesPerRow: crop.width * 3 * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Could not create the actual encoded caption OCR crop.") }
        context.interpolationQuality = .high
        context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width * 3, height: crop.height * 3))
        guard let enlarged = context.makeImage() else { throw Failure(detail: "Could not enlarge encoded caption crop.") }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = false
        request.minimumTextHeight = 0.02
        guard let language = try request.supportedRecognitionLanguages().first(where: {
            $0.lowercased().hasPrefix("en")
        }) else { throw Failure(detail: "English Vision OCR unavailable for encoded caption qualification.") }
        request.recognitionLanguages = [language]
        try VNImageRequestHandler(cgImage: enlarged, orientation: .up, options: [:]).perform([request])
        try Task.checkCancellation()
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        let tokens = text.uppercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
        return Set(tokens).intersection(vocabulary)
    }
}
#endif
