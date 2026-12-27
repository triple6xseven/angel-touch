#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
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
}
#endif
