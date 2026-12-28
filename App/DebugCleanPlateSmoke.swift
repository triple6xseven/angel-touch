#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

@MainActor
enum DebugCleanPlateSmoke {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    private static func frame(_ asset: AVAsset, time: Double, composition: AVVideoComposition? = nil) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = composition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [Int] {
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let p = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Failure(detail: "Cannot sample clean plate pixels.") }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return withExtendedLifetime(ctx) { [Int(p[0]), Int(p[1]), Int(p[2])] }
    }

    private static func png(_ image: CGImage, _ name: String) throws {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: url)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure(detail: "Could not write background repair proof.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(detail: "Could not finalize proof.") }
    }

    static func run() async throws -> String {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("CleanPlateSmoke-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("clean-plate.mov")
        // The real moving checkerboard is absent after one second. This
        // creates a genuine observed clean plate, not an invented background.
        try await DebugPrivacySmoke.writeFixture(source, showUntil: 24)
        let bytes = try Data(contentsOf: source)
        let asset = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        guard let region = UnitRegion(x: 36.0/320, y: 62.0/180, width: 96.0/320, height: 56.0/180),
              let clean = CleanPlate(region: region, referenceSourceTick: 900)
        else { throw Failure(detail: "Bad repair fixture.") }
        var p = Project(assets: [asset], clips: [clip], canvasWidth: 320, canvasHeight: 180)
        try p.setCleanPlate(clipID: clip.id, plate: clean)
        let _ = try p.split(clipID: clip.id, atTimelineTick: 600)
        let reopened = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        guard reopened == p else { throw Failure(detail: "Clean reference did not survive split/reopen.") }
        let prepared = try await MediaPipeline.prepare(reopened)
        let url = root.appendingPathComponent("background-repair.mp4")
        try await MediaPipeline.export(prepared, to: url)
        let rawURL = try MediaPipeline.mediaURL(for: asset)
        let raw = AVURLAsset(url: rawURL)
        let before = try await frame(raw, time: 0.5)
        let reference = try await frame(raw, time: 1.5)
        let player = prepared.makePlayerItem()
        let preview = try await frame(player.asset, time: 0.5, composition: player.videoComposition)
        let after = try await frame(AVURLAsset(url: url), time: 0.5)
        func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } }
        var initialDistance = 0, repairedDistance = 0, previewDistance = 0
        for y in [78, 86, 94, 102] {
            for x in [56, 64, 72, 80, 88, 96] {
                let b = try pixel(before, x: x, y: y)
                let ref = try pixel(reference, x: x, y: y)
                let fixed = try pixel(after, x: x, y: y)
                let shown = try pixel(preview, x: x, y: y)
                initialDistance += distance(b, ref)
                repairedDistance += distance(fixed, ref)
                previewDistance += distance(fixed, shown)
            }
        }
        let outsideBefore = try pixel(before, x: 250, y: 90)
        let outsideAfter = try pixel(after, x: 250, y: 90)
        let latter = try await frame(AVURLAsset(url: url), time: 1.5)
        let laterPixel = try pixel(latter, x: 80, y: 94)
        let referencePixel = try pixel(reference, x: 80, y: 94)
        guard initialDistance > 2000, repairedDistance < initialDistance / 4,
              previewDistance < 24 * 50,
              distance(outsideBefore, outsideAfter) < 70, distance(laterPixel, referencePixel) < 70,
              abs(try await AVURLAsset(url: url).load(.duration).seconds - 2) < 0.1,
              try Data(contentsOf: rawURL) == bytes else {
            throw Failure(detail: "Background repair did not recover observed clean pixels: before \(initialDistance), repaired \(repairedDistance), preview \(previewDistance).")
        }
        try png(before, "Angel-repair-before.png")
        try png(after, "Angel-repair-after.png")
        return "Real 2s MP4 static-camera repair: object absent from reference; decoded selected-region color error \(initialDistance) → \(repairedDistance), preview/MP4 agreed, outside region and original preserved, split/reopen retained reference."
    }
}
#endif
