#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

@MainActor
enum MotionSmoke {
    private struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// Reuse DebugRenderSmoke's three-second still with a red left half and
    /// green right half. Splitting inside the move must not restart it.
    static func qualify(_ still: Project, in folder: URL) async throws -> String {
        var project = still
        let id = project.clips[0].id
        try project.setMotion(clipID: id, preset: .driftLeft)
        try project.split(clipID: id, atTimelineTick: 815)
        let prepared = try await MediaPipeline.prepare(project)
        let url = folder.appendingPathComponent("motion.mp4")
        try await MediaPipeline.export(prepared, to: url)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        let exported = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        for generator in [preview, exported] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for second in [Int64(1), Int64(2)] {
                let frame = try await generator.image(at: CMTime(value: second, timescale: 1)).image
                let rect = CGRect(x: frame.width / 2 - 2, y: frame.height / 2 - 2, width: 4, height: 4)
                guard let center = frame.cropping(to: rect),
                      let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue),
                      let pixel = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { throw Failure(errorDescription: "Cannot sample motion frame.") }
                ctx.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let delta = withExtendedLifetime(ctx) { Int(pixel[0]) - Int(pixel[1]) }
                guard (second == 1 ? delta > 60 : delta < -60) else {
                    throw Failure(errorDescription: "Motion lost the red-to-green drift across the split at \(second)s.")
                }
            }
        }
        // The grade/key compositor must not freeze the motion or drop a
        // foreground effect when the same project also needs custom rendering.
        // Reopen the edited project explicitly before decoding the result.
        guard let grade = ClipColorGrade(exposureQuarterStops: 1, contrastPercent: 100,
                                         saturationPercent: 100, warmthPercent: 0)
        else { throw Failure(errorDescription: "Invalid motion grade fixture.") }
        for i in project.clips.indices {
            project.clips[i].colorGrade = grade
            project.clips[i].chromaKey = .standard
        }
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        guard reopened == project else { throw Failure(errorDescription: "Motion/effects changed on reopening.") }
        let combined = try await MediaPipeline.prepare(reopened, fullResolutionStills: true)
        let combinedURL = folder.appendingPathComponent("motion-grade-key.mp4")
        try await MediaPipeline.export(combined, to: combinedURL)
        let combinedItem = combined.makePlayerItem()
        let combinedPreview = AVAssetImageGenerator(asset: combinedItem.asset)
        combinedPreview.videoComposition = combinedItem.videoComposition
        let combinedExport = AVAssetImageGenerator(asset: AVURLAsset(url: combinedURL))
        for generator in [combinedPreview, combinedExport] {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for second in [Int64(1), Int64(2)] {
                let frame = try await generator.image(at: CMTime(value: second, timescale: 1)).image
                let rect = CGRect(x: frame.width / 2 - 2, y: frame.height / 2 - 2, width: 4, height: 4)
                guard let center = frame.cropping(to: rect),
                      let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue),
                      let pixel = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { throw Failure(errorDescription: "Cannot sample combined motion/effects frame.") }
                ctx.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let (r, g, b) = withExtendedLifetime(ctx) { (Int(pixel[0]), Int(pixel[1]), Int(pixel[2])) }
                guard (second == 1 ? r - g > 60 && r > 100 : max(r, max(g, b)) < 45) else {
                    throw Failure(errorDescription: "Motion+grade+key drift mismatch at \(second)s: \(r),\(g),\(b).")
                }
            }
        }
        return "Motion drift across a split: native clean preview/MP4 move red to green; reopened graded/keyed preview/MP4 move red to transparent black."
    }

    /// A nonuniform custom path on actual video, with two speed segments.
    /// Source 0.998s/2s maps to output 0.5s/2.5s, across a split.
    static func qualifyCustom(videoURL: URL, in folder: URL) async throws -> String {
        let asset = try await MediaPipeline.importFile(videoURL)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let original = try MediaPipeline.mediaURL(for: asset)
        let bytes = try Data(contentsOf: original)
        guard asset.kind == .video, asset.durationTicks == 1800,
              let curve = CameraCurve(points: [
                .init(position: 0, zoom: 100, x: 0, y: 0),
                .init(position: 333, zoom: 150, x: 200, y: -80),
                .init(position: 667, zoom: 150, x: -200, y: 80),
                .init(position: 1000, zoom: 100, x: 0, y: 0)
              ]), let fast = VelocityPiece(sourceTicks: 600, timelineTicks: 300),
              let slow = VelocityPiece(sourceTicks: 1200, timelineTicks: 2400),
              let plan = VelocityPlan(pieces: [fast, slow])
        else { throw Failure(errorDescription: "Invalid custom camera fixture.") }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: 1800)
        var project = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        try project.setCameraCurve(clipID: clip.id, curve: curve)
        project.clips[0].velocityPlan = plan
        try project.validate()
        try project.split(clipID: clip.id, atTimelineTick: 900)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        guard project == reopened else { throw Failure(errorDescription: "Custom camera persistence mismatch.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let url = folder.appendingPathComponent("custom-camera.mp4")
        try await MediaPipeline.export(prepared, to: url)
        let item = prepared.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        let exported = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
        var observed: [Int] = []
        for (index, generator) in [preview, exported].enumerated() {
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            for tick in [Int64(300), Int64(1500)] {
                let frame = try await generator.image(at: CMTime(value: tick, timescale: 600)).image
                let rect = CGRect(x: frame.width/2-2, y: frame.height/2-2, width: 4, height: 4)
                guard let center = frame.cropping(to: rect),
                      let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue),
                      let pixel = ctx.data?.assumingMemoryBound(to: UInt8.self)
                else { throw Failure(errorDescription: "Cannot sample custom camera frame.") }
                ctx.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                let delta = withExtendedLifetime(ctx) { Int(pixel[0]) - Int(pixel[1]) }
                guard tick == 300 ? delta > 60 : delta < -60 else {
                    throw Failure(errorDescription: "Custom camera preview/export lost the retimed path at \(tick): \(delta).")
                }
                observed.append(delta)
                if index == 1 {
                    let path = documents.appendingPathComponent(tick == 300 ? "ZXC-camera-path-red.png" : "ZXC-camera-path-green.png")
                    guard let writer = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil)
                    else { throw Failure(errorDescription: "Cannot write camera path proof.") }
                    CGImageDestinationAddImage(writer, frame, nil)
                    guard CGImageDestinationFinalize(writer) else { throw Failure(errorDescription: "Camera path PNG failed.") }
                }
            }
        }
        guard try Data(contentsOf: original) == bytes else {
            throw Failure(errorDescription: "Custom path modified the original.")
        }
        return "CAMERA_PATH_V1: actual video 2x/0.5x across split and reopen, preview/MP4 red→green \(observed), original unchanged."
    }

}
#endif
