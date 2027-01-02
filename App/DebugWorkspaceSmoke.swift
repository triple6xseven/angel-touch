// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Native workspace-preview qualification on disposable generated assets.
/// Checks actual thumbnail decode (including EXIF rotation), not UI-only
/// mock images; the real editor screenshot and playback checks remain separate.
@MainActor
enum DebugWorkspaceSmoke {
    private struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    static func run() async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-workspace-" + UUID().uuidString,
                                                                 isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let videoURL = try await DemoFixture.make()
        defer { try? fm.removeItem(at: videoURL) }
        let audioURL = try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at: audioURL) }
        let photoURL = root.appendingPathComponent("portrait-orientation.jpg")
        try writeRotatedPhoto(photoURL)

        let video = try await MediaPipeline.importFile(videoURL)
        defer { try? MediaPipeline.discardUncommittedImport(video) }
        let still = try await MediaPipeline.importFile(photoURL)
        defer { try? MediaPipeline.discardUncommittedImport(still) }
        let audio = try await MediaPipeline.importFile(audioURL)
        defer { try? MediaPipeline.discardUncommittedImport(audio) }
        guard video.kind == .video, still.kind == .image, audio.kind == .audio,
              audio.filename == "Diagnostic-Pulses.wav" else {
            throw Failure(detail: "Ordinary import did not produce the native video/image/audio fixture assets.")
        }

        // All byte comparisons below are on these small synthetic assets,
        // never the user's media or a real editing workspace.
        let originals = try [video, still, audio].map { asset in
            try Data(contentsOf: MediaPipeline.mediaURL(for: asset))
        }
        let unit = Int64(Project.timescale)
        let sampleTick = unit * 2
        let started = ProcessInfo.processInfo.systemUptime
        let landscape = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick)
        let thumbnailMS = (ProcessInfo.processInfo.systemUptime - started) * 1_000
        guard case let .image(videoThumb) = landscape,
              videoThumb.width > 0, videoThumb.height > 0,
              videoThumb.width <= 128, videoThumb.height <= 72,
              abs(Double(videoThumb.width) / Double(videoThumb.height) - 16.0 / 9) < 0.035 else {
            throw Failure(detail: "Native landscape video thumbnail was not a genuine bounded 16:9 image.")
        }
        // DemoFixture draws a fixed mint square at bottom-right. Verify its
        // actual decoded small-frame pixels, not just the image dimensions.
        let mintX = 606 * videoThumb.width / 640
        let mintY = 326 * videoThumb.height / 360
        let marker = try pixel(videoThumb, x: mintX, y: mintY)
        guard marker.g > 130, marker.g > marker.r + 35, marker.b > marker.r + 25 else {
            throw Failure(detail: "Landscape thumbnail lost its known bottom-right mint marker or was flipped.")
        }
        let replay = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick)
        guard case let .image(repeated) = replay,
              repeated.width == videoThumb.width, repeated.height == videoThumb.height,
              try pixel(repeated, x: mintX, y: mintY) == marker else {
            throw Failure(detail: "Repeat thumbnail request did not reproduce the same decoded frame.")
        }
        let cover = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick, purpose: .projectCover)
        guard case let .image(videoCover) = cover,
              videoCover.width >= 400, videoCover.width <= 512,
              abs(Double(videoCover.width) / Double(videoCover.height) - 16.0 / 9) < 0.035 else {
            throw Failure(detail: "Project video cover did not decode at its independent high-quality profile.")
        }
        let coverMarker = try pixel(videoCover, x: 606 * videoCover.width / 640, y: 326 * videoCover.height / 360)
        guard coverMarker.g > 130, coverMarker.g > coverMarker.r + 35, coverMarker.b > coverMarker.r + 25,
              case let .image(cachedCover) = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick, purpose: .projectCover),
              cachedCover.width == videoCover.width, cachedCover.height == videoCover.height,
              case let .image(stillCheap) = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick),
              stillCheap.width == videoThumb.width, stillCheap.height == videoThumb.height else {
            throw Failure(detail: "Independent thumbnail profiles lost a real marker or changed the timeline cache.")
        }
        let invalid = await TimelineThumbnails.load(asset: video, sourceTick: video.durationTicks)
        guard case .unavailable = invalid else {
            throw Failure(detail: "Thumbnail request at the exclusive source endpoint was accepted.")
        }

        // Raw JPEG pixels are 1024x512, red at the left and blue at the right;
        // EXIF orientation 6 rotates them clockwise. Native still thumbnail
        // must be portrait and preserve red above blue after the transform.
        let photo = await TimelineThumbnails.load(asset: still, sourceTick: 0)
        guard case let .image(portrait) = photo,
              portrait.width > 0, portrait.height > 0,
              portrait.width <= 128, portrait.height <= 128,
              abs(Double(portrait.width) / Double(portrait.height) - 0.5) < 0.03 else {
            throw Failure(detail: "EXIF photo thumbnail failed portrait orientation/aspect/bounds.")
        }
        let top = try pixel(portrait, x: portrait.width / 2, y: portrait.height / 4)
        let bottom = try pixel(portrait, x: portrait.width / 2, y: portrait.height * 3 / 4)
        guard top.r > 150, top.r > top.g + 70, top.r > top.b + 70,
              bottom.b > 150, bottom.b > bottom.r + 70, bottom.b > bottom.g + 70 else {
            throw Failure(detail: "EXIF thumbnail displayed the portrait in the wrong direction.")
        }
        let stillCover = await TimelineThumbnails.load(asset: still, sourceTick: 0, purpose: .projectCover)
        guard case let .image(portraitCover) = stillCover,
              portraitCover.width == 256, portraitCover.height == 512 else {
            throw Failure(detail: "High-resolution EXIF cover did not preserve the oriented aspect.")
        }
        let fineLight = try pixel(portraitCover, x: 128, y: 50)
        let fineDark = try pixel(portraitCover, x: 128, y: 54)
        guard fineLight.r > 185, fineLight.g > 185, fineLight.b > 185,
              fineDark.r < 70, fineDark.g < 70, fineDark.b < 70 else {
            throw Failure(detail: "Project cover lost its fine-detail stripe fixture.")
        }
        let noImage = await TimelineThumbnails.load(asset: audio, sourceTick: 0)
        guard case .unavailable = noImage else {
            throw Failure(detail: "Audio-only track supplied a fake image thumbnail.")
        }

        // Native editor audio fixture has real 20ms pulse evidence and enough
        // observed attacks for its guide. Nothing is inferred from a UI label.
        let bed = Clip(assetID: audio.id, sourceDurationTicks: audio.durationTicks,
                       timelineStartTicks: unit, track: 1)
        let beat = try await BeatScan.analyze(asset: audio, clip: bed)
        guard abs(Double(audio.durationTicks) / Double(unit) - 6) < 0.02,
              let guide = beat.guide, guide.timelineTicks.count >= 8,
              let bpm = guide.estimatedBPM, (117...123).contains(bpm) else {
            throw Failure(detail: "Six-second diagnostic audio did not produce a useful native 120 BPM guide.")
        }

        // Real project asset references on two distinct lanes, with a
        // deliberately two-second video-lane gap. Verify timeline geometry
        // respects duration, overlapping independent audio and visible ticks.
        let v = Clip(assetID: video.id, sourceDurationTicks: video.durationTicks)
        let endV = v.timelineStartTicks + v.sourceDurationTicks
        let p = Clip(assetID: still.id, sourceDurationTicks: still.durationTicks,
                     timelineStartTicks: endV + 2 * unit)
        let project = Project(assets: [video, audio, still], clips: [v, p, bed],
                              canvasWidth: 1080, canvasHeight: 1920)
        try project.validate()
        let duration = project.clips.map { $0.timelineStartTicks + $0.sourceDurationTicks }.max()!
        guard let fit = TimelineViewport(durationTicks: duration, viewportWidth: 320, zoom: 1),
              let zoom = TimelineViewport(durationTicks: duration, viewportWidth: 320, zoom: 2),
              fit.contentWidth == 320, zoom.contentWidth == 640,
              fit.x(forTick: duration) == 320, zoom.x(forTick: duration) == 640,
              zoom.x(forTick: p.timelineStartTicks) > zoom.x(forTick: endV),
              abs((zoom.x(forTick: p.timelineStartTicks) - zoom.x(forTick: endV)) -
                  640 * Double(2 * unit) / Double(duration)) < 1e-6,
              zoom.tick(atX: zoom.x(forTick: p.timelineStartTicks)) == p.timelineStartTicks,
              zoom.tick(atX: zoom.x(forTick: bed.timelineStartTicks)) == bed.timelineStartTicks,
              bed.track != v.track && bed.timelineStartTicks < endV,
              BeatScan.isCurrent(beat, project: project) else {
            throw Failure(detail: "Workspace viewport collapsed actual timeline intervals, lane overlap, gap or inverse mapping.")
        }
        let marks = zoom.rulerMarks(visibleStartX: 80, visibleWidth: 320)
        guard !marks.isEmpty, marks.count <= TimelineViewport.maximumRulerMarks,
              zip(marks, marks.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              marks.allSatisfy({ (80...400).contains(zoom.x(forTick: $0)) }) else {
            throw Failure(detail: "Zoomed timeline ruler marks are not monotonic and clipped to the visible viewport.")
        }
        let after = try [video, still, audio].map { asset in
            try Data(contentsOf: MediaPipeline.mediaURL(for: asset))
        }
        guard after == originals else {
            throw Failure(detail: "Thumbnail or workspace analysis modified a source file.")
        }

        // Reopening older photo drafts must not require the original
        // generated 3-second preview proxy to survive an update. Exercise
        // real missing and corrupt files without altering source or draft.
        let originalURL = try MediaPipeline.mediaURL(for: still)
        let proxyURL = originalURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("still.mov")
        let archived = Project(assets: [still], clips: [Clip(assetID: still.id, sourceDurationTicks: 1200)],
                               canvasWidth: 180, canvasHeight: 360)
        let draftID = UUID().uuidString
        try WorkspaceProjects.save(archived, id: draftID, root: root)
        let savedPath = try WorkspaceProjects.url(for: draftID, root: root)
        let savedBytes = try Data(contentsOf: savedPath)
        let reopened = try WorkspaceProjects.readDocument(draftID, root: root)
        let plateRoot = root.appendingPathComponent("generated-plate",isDirectory:true)
        try fm.createDirectory(at:plateRoot,withIntermediateDirectories:false)
        let plate = plateRoot.appendingPathComponent("black-v1.mov")
        try Data().write(to:plate) // old interrupted cache, not a user source
        try fm.removeItem(at: proxyURL)
        func verifyRecoveredFrame() async throws {
            let prepared = try await MediaPipeline.prepare(reopened.activeProject, debugGeneratedPlateRoot:plateRoot)
            let item = prepared.makePlayerItem()
            let generator = AVAssetImageGenerator(asset: item.asset)
            generator.videoComposition = item.videoComposition
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let frame = try await generator.image(at: CMTime(value: 600, timescale: 600)).image
            let upper = try pixel(frame, x: frame.width/2, y: frame.height/4)
            let lower = try pixel(frame, x: frame.width/2, y: frame.height*3/4)
            guard upper.r > 150, upper.r > upper.b + 70,
                  lower.b > 150, lower.b > lower.r + 70,
                  try Data(contentsOf: originalURL) == originals[1],
                  try Data(contentsOf: savedPath) == savedBytes else {
                throw Failure(detail: "Recovered legacy photo preview lost pixels or modified saved bytes.")
            }
        }
        try await verifyRecoveredFrame()
        guard !fm.fileExists(atPath: proxyURL.path) else {
            throw Failure(detail: "Recovery unexpectedly modified the project-owned proxy.")
        }
        let corruptProxy = Data("corrupt preview proxy".utf8)
        try corruptProxy.write(to: proxyURL)
        try await verifyRecoveredFrame()
        guard try Data(contentsOf: proxyURL) == corruptProxy else {
            throw Failure(detail: "Recovery overwrote a pre-existing damaged preview.")
        }
        // Same shared cache affects a fresh video project even if the user's
        // real source is intact. Verify actual black gap and picture pixels.
        let repairedPlate = try Data(contentsOf:plate)
        guard !repairedPlate.isEmpty else { throw Failure(detail:"Zero-byte generated plate did not recover.") }
        try Data("invalid generated plate".utf8).write(to:plate,options:.atomic)
        let videoProject = Project(assets:[video],clips:[Clip(assetID:video.id,sourceDurationTicks:1200,timelineStartTicks:600)],
                                   canvasWidth:320,canvasHeight:180)
        let fresh = try await MediaPipeline.prepare(videoProject,debugGeneratedPlateRoot:plateRoot)
        let item = fresh.makePlayerItem()
        let generator = AVAssetImageGenerator(asset:item.asset)
        generator.videoComposition = item.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let gap = try await generator.image(at:CMTime(value:300,timescale:600)).image
        let black = try pixel(gap,x:gap.width/2,y:gap.height/2)
        let picture = try await generator.image(at:CMTime(value:900,timescale:600)).image
        let mint = try pixel(picture,x:606*picture.width/640,y:326*picture.height/360)
        guard black.r < 30,black.g < 30,black.b < 30,
              mint.g > 130,mint.g > mint.r+35,mint.b > mint.r+25,
              try Data(contentsOf:MediaPipeline.mediaURL(for:video)) == originals[0],
              try Data(contentsOf:plate) != Data("invalid generated plate".utf8) else {
            throw Failure(detail:"A damaged shared plate blocked fresh video or changed its decoded pixels.")
        }

        // Match the exact failed Release layout: 3 disjoint movie cuts,
        // a leading gap and an independent video lane. Verify an actual
        // private compatible movie, then decode its gap and both lanes.
        let gapped = Project(assets: [video, audio], clips: [
            Clip(assetID: video.id, sourceStartTicks: 300, sourceDurationTicks: 600, timelineStartTicks: 600),
            Clip(assetID: video.id, sourceDurationTicks: 600, timelineStartTicks: 1500),
            Clip(assetID: video.id, sourceDurationTicks: 600, timelineStartTicks: 2400, track: 2),
            Clip(assetID: audio.id, sourceDurationTicks: 3000, track: 1)
        ], canvasWidth: 320, canvasHeight: 180)
        let gappedGraph = try await MediaPipeline.prepare(gapped, debugGeneratedPlateRoot: plateRoot)
        guard MediaPipeline.canRenderCompatiblePreview(gappedGraph) else { throw Failure(detail: "Small compatible preview was not admitted.") }
        let compatible = try await MediaPipeline.renderCompatiblePreview(gappedGraph)
        let compatibleAsset = AVURLAsset(url: compatible.url)
        let compatibleAudio = try await compatibleAsset.loadTracks(withMediaType:.audio)
        let preparedAudio = try await gappedGraph.makePlayerItem().asset.loadTracks(withMediaType: .audio)
        guard !preparedAudio.isEmpty, compatibleAudio.count == 1 else {
            throw Failure(detail:"Compatible preview lost authored audio.")
        }
        let compatibleGenerator = AVAssetImageGenerator(asset: compatibleAsset)
        compatibleGenerator.requestedTimeToleranceBefore = .zero
        compatibleGenerator.requestedTimeToleranceAfter = .zero
        for time in [300, 1350, 2250, 2700, 900] {
            let frame = try await compatibleGenerator.image(at: CMTime(value: Int64(time), timescale: 600)).image
            guard frame.width == 320, frame.height == 180 else { throw Failure(detail: "Compatible preview canvas changed.") }
            if [300, 1350, 2250].contains(time) {
                let color = try pixel(frame, x: 160, y: 90)
                guard max(color.r, color.g, color.b) < 30 else { throw Failure(detail: "Compatible preview filled an authored gap with picture.") }
            } else {
                let color = try pixel(frame, x: 303, y: 163)
                guard color.g > 130, color.g > color.r + 35, color.b > color.r + 25 else {
                    throw Failure(detail: "Compatible preview lost actual picture on a timeline lane.")
                }
            }
        }
        guard try Data(contentsOf: MediaPipeline.mediaURL(for: video)) == originals[0] else {
            throw Failure(detail: "Compatible preview mutated the original source.")
        }
        let playerFailure=try await TransportFailureQualification.run(validURL:MediaPipeline.mediaURL(for:video))
        // Remove only the generated uncommitted fixture and show that its
        // previous thumbnail cannot bypass a fresh source identity check.
        try MediaPipeline.discardUncommittedImport(video)
        let stale = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick)
        guard case .unavailable = stale,
              case .unavailable = await TimelineThumbnails.load(asset: video, sourceTick: sampleTick, purpose: .projectCover) else {
            throw Failure(detail: "Thumbnail cache supplied a decoded image after its source was removed.")
        }
        try Task.checkCancellation()
        let ruler = try AdjustmentRulerQualification.run()
        return String(format: "Workspace native media: %dx%d landscape video thumbnail (mint position verified, repeat exact, missing/endpoint unavailable), %dx%d EXIF-rotated portrait (red above blue), audio no fake frame; six-second pulse fixture %d observed guide marks at %.2f BPM. Timeline real two-second gap %.2f points, overlapping audio lane, exact inverse mapping, %d visible ruler marks; source bytes unchanged. Video thumbnail %.3f ms. Not a screenshot or device performance claim.",
                      videoThumb.width, videoThumb.height, portrait.width, portrait.height,
                      guide.timelineTicks.count, bpm,
                      zoom.x(forTick: p.timelineStartTicks) - zoom.x(forTick: endV), marks.count, thumbnailMS) +
            " | PROJECT_COVER_V1: actual video cover \(videoCover.width)×\(videoCover.height), EXIF still \(portraitCover.width)×\(portraitCover.height), fine stripe pixels preserved and cheap timeline cache unchanged." + " | LEGACY_PHOTO_PROXY_V1: actual flat draft reopened with missing and corrupt preview; decoded red/blue frame, original/draft/proxy bytes unchanged. | SHARED_PLATE_RECOVERY_V1: actual zero-byte plate and invalid movie cache repaired, old photo and fresh video frame pixels verified, black gap and source bytes intact. | " + ruler + " | " + playerFailure + " | COMPATIBLE_PREVIEW_MEDIA_V1: actual 5-second three-cut, two-picture-lane movie with an independent audio bed, exact decoded video/audio coverage, all three gap samples black, both sampled picture lanes retain the mint marker, original unchanged. Private file, not a user export."
    }

    private struct RGB: Equatable { let r, g, b: Int }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> RGB {
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))
        else { throw Failure(detail: "Could not read a native verification pixel.") }
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { throw Failure(detail: "Could not rasterize a verification pixel.") }
        return RGB(r: Int(bytes[0]), g: Int(bytes[1]), b: Int(bytes[2]))
    }

    private static func writeRotatedPhoto(_ output: URL) throws {
        guard let context = CGContext(data: nil, width: 1024, height: 512, bitsPerComponent: 8,
                bytesPerRow: 1024 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Could not construct the portrait verification image.") }
        context.setFillColor(red: 0.9, green: 0.04, blue: 0.04, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        context.setFillColor(red: 0.04, green: 0.04, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 512, y: 0, width: 512, height: 512))
        for i in 0..<8 {
            let value: CGFloat = i.isMultiple(of: 2) ? 1 : 0
            context.setFillColor(red: value, green: value, blue: value, alpha: 1)
            context.fill(CGRect(x: 96 + 8*i, y: 0, width: 8, height: 512))
        }
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL,
                        UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure(detail: "Could not prepare EXIF portrait JPEG fixture.") }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6, kCGImageDestinationLossyCompressionQuality: 0.98
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw Failure(detail: "Could not write EXIF portrait JPEG fixture.")
        }
        guard let source = CGImageSourceCreateWithURL(output as CFURL, nil),
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              (metadata[kCGImagePropertyOrientation] as? NSNumber)?.intValue == 6 else {
            throw Failure(detail: "Portrait JPEG fixture did not contain the requested EXIF orientation.")
        }
    }
}
#endif
