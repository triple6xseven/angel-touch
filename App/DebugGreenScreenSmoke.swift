// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Actual native decoded pixels: no mock preview or mathematical-only gate.
@MainActor
enum DebugGreenScreenSmoke {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }
    private static let side = 320

    static func run() async throws -> String {
        let fm = FileManager.default
        let documents = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let beforePNG = documents.appendingPathComponent("ZXC-key-before.png")
        let afterPNG = documents.appendingPathComponent("ZXC-key-after.png")
        for path in [beforePNG, afterPNG] where fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
        let root = fm.temporaryDirectory.appendingPathComponent("zxc-key-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let bgURL = root.appendingPathComponent("blue.png")
        let fgURL = root.appendingPathComponent("green-red.png")
        try fixture(background: true, url: bgURL)
        try fixture(background: false, url: fgURL)
        let bg = try await MediaPipeline.importFile(bgURL)
        defer { try? MediaPipeline.discardUncommittedImport(bg) }
        let fg = try await MediaPipeline.importFile(fgURL)
        defer { try? MediaPipeline.discardUncommittedImport(fg) }
        let original = try Data(contentsOf: MediaPipeline.mediaURL(for: fg))
        let base = Clip(assetID: bg.id, sourceDurationTicks: 600)
        let top = Clip(assetID: fg.id, sourceDurationTicks: 600, timelineStartTicks: 600)
        var neutral = Project(assets: [bg, fg], clips: [base, top], canvasWidth: side, canvasHeight: side)
        try neutral.moveVisualToOverlay(clipID: top.id, at: 0)
        var keyed = neutral
        try keyed.setChromaKey(clipID: top.id, settings: .standard)
        var mono = keyed
        let gray = ClipColorGrade(exposureQuarterStops: 0, contrastPercent: 100, saturationPercent: 0, warmthPercent: 0)
        try mono.setColorGrade(clipID: top.id, grade: gray)
        let a = try await MediaPipeline.prepare(neutral)
        let b = try await MediaPipeline.prepare(keyed)
        let c = try await MediaPipeline.prepare(mono)
        guard a.makePlayerItem().videoComposition?.customVideoCompositorClass == nil,
              b.makePlayerItem().videoComposition?.customVideoCompositorClass != nil else {
            throw Failure(detail: "Neutral fallback or green screen compositor selection failed.")
        }
        let beforeURL = root.appendingPathComponent("neutral.mp4")
        let afterURL = root.appendingPathComponent("keyed.mp4")
        let monoURL = root.appendingPathComponent("keyed-mono.mp4")
        try await MediaPipeline.export(a, to: beforeURL)
        try await MediaPipeline.export(b, to: afterURL)
        try await MediaPipeline.export(c, to: monoURL)
        let before = try await decode(beforeURL, label: "neutral")
        let after = try await decode(afterURL, label: "keyed")
        let graded = try await decode(monoURL, label: "keyed monochrome")
        let item = b.makePlayerItem()
        let preview = AVAssetImageGenerator(asset: item.asset)
        preview.videoComposition = item.videoComposition
        let live = try await frame(preview, tick: 0, label: "keyed preview start")
        let aLeft = try pixel(before, x: 80), aRight = try pixel(before, x: 240)
        let bLeft = try pixel(after, x: 80), bRight = try pixel(after, x: 240)
        let cLeft = try pixel(graded, x: 80), cRight = try pixel(graded, x: 240)
        let pLeft = try pixel(live, x: 80), pRight = try pixel(live, x: 240)
        guard aLeft[1] > 110, aLeft[1] > max(aLeft[0], aLeft[2]) + 70,
              isRed(aRight), isBlue(bLeft), isRed(bRight), isBlue(cLeft),
              cRight.max()! - cRight.min()! < 18, cRight[0] > 40,
              zip(pLeft, bLeft).allSatisfy({ abs($0.0 - $0.1) < 30 }),
              zip(pRight, bRight).allSatisfy({ abs($0.0 - $0.1) < 30 }) else {
            throw Failure(detail: "Actual matte/grade/preview mismatch: \(aLeft)/\(aRight) → \(bLeft)/\(bRight); mono \(cLeft)/\(cRight); preview \(pLeft)/\(pRight).")
        }
        guard try Data(contentsOf: MediaPipeline.mediaURL(for: fg)) == original else {
            throw Failure(detail: "Original green-screen media changed.")
        }
        try png(before, url: beforePNG)
        try png(after, url: afterPNG)
        return "Native 320×320 1s MP4 overlay: green \(aLeft) → underlying blue \(bLeft); red foreground \(bRight) preserved; monochrome grade changes only surviving foreground \(cRight); preview/export pixels agree and original untouched. No object segmentation, adaptive key or physical-device performance claim."
    }

    private static func isBlue(_ p: [Int]) -> Bool { p[2] > 100 && p[2] > max(p[0], p[1]) + 65 }
    private static func isRed(_ p: [Int]) -> Bool { p[0] > 100 && p[0] > max(p[1], p[2]) + 65 }
    private static func decode(_ url: URL, label: String) async throws -> CGImage {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration)
        guard duration.isNumeric, abs(duration.seconds - 1) <= 0.1,
              try await asset.loadTracks(withMediaType: .video).count == 1 else {
            throw Failure(detail: "\(label): expected a real one-second picture stream.")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        defer { generator.cancelAllCGImageGeneration() }
        // Both picture sources are deliberately static from 0 to 1s;
        // AVFoundation may store a single held sample at t=0. Require that
        // exact frame instead of assuming a compressed sample at t=0.5.
        return try await frame(generator, tick: 0, label: label)
    }
    private static func frame(_ generator: AVAssetImageGenerator, tick: Int64, label: String) async throws -> CGImage {
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let t = CMTime(value: tick, timescale: Project.timescale)
        let result = try await generator.image(at: t)
        guard result.actualTime.isNumeric, abs(result.actualTime.seconds - t.seconds) < 0.002,
              result.image.width == side, result.image.height == side else {
            throw Failure(detail: "\(label): requested \(t.seconds)s, got \(result.actualTime.seconds)s, \(result.image.width)×\(result.image.height).")
        }
        return result.image
    }

    private static func fixture(background: Bool, url: URL) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Failure(detail: "Could not create fixture.") }
        ctx.setFillColor(red: 0.10, green: 0.18, blue: 0.85, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        if !background {
            ctx.setFillColor(red: 0.05, green: 0.84, blue: 0.07, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: side / 2, height: side))
            ctx.setFillColor(red: 0.88, green: 0.09, blue: 0.08, alpha: 1)
            ctx.fill(CGRect(x: side / 2, y: 0, width: side / 2, height: side))
        }
        guard let image = ctx.makeImage() else { throw Failure(detail: "Could not make fixture image.") }
        try png(image, url: url)
    }

    private static func pixel(_ image: CGImage, x: Int) throws -> [Int] {
        guard let patch = image.cropping(to: CGRect(x: x - 3, y: side / 2 - 3, width: 7, height: 7)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure(detail: "Missing pixel patch.") }
        var rgba = [UInt8](repeating: 0, count: 7 * 7 * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: 7, height: 7, bitsPerComponent: 8,
                                      bytesPerRow: 28, space: space, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                      CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(patch, in: CGRect(x: 0, y: 0, width: 7, height: 7))
            return true
        }
        guard ok else { throw Failure(detail: "Missing decoded pixel colors.") }
        return (0..<3).map { channel in stride(from: channel, to: rgba.count, by: 4).map { Int(rgba[$0]) }.reduce(0, +) / 49 }
    }

    private static func png(_ image: CGImage, url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure(detail: "Could not create PNG.") }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw Failure(detail: "Could not save PNG.") }
    }
}
#endif
