#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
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
    static func writeFixture(_ url: URL, showUntil: Int? = nil, pitchTailMarker: Bool = false) async throws {
        let fps = pitchTailMarker ? 60 : Self.fps
        let frames = pitchTailMarker ? 120 : Self.frames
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
        for i in 0..<frames {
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
                if pitchTailMarker && i == frames-1 {
                    context.setFillColor(red: 0.1, green: 0.92, blue: 0.1, alpha: 1)
                    context.fill(CGRect(x: 250, y: 70, width: 50, height: 40))
                    return true
                }
                if let showUntil, i >= showUntil { return true }
                let x = 40 + i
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
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: Int32(fps)))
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
        guard try Data(contentsOf: rawURL) == original else { throw Failure(detail: "Privacy edit mutated the original.") }
        return "Real 2s MP4: blur/pixelate reduced measured checkerboard detail; local Vision tracking \(samples.count) samples, decoded opaque mask covered known moving target across split/reopen; original unchanged. Synthetic target only, review real footage."
    }
}
#endif
