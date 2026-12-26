#if DEBUG
import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Simulator-only qualification with a deliberately artificial, local image.
/// Never modifies the user's editing workspace or requires any sign-in.
@MainActor
enum DebugRenderSmoke {
    struct Receipt: Codable {
        let ok: Bool
        let observations: [String]
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run() async {
        let fm = FileManager.default
        var observed: [String] = []
        do {
            let folder = try fm.url(for: .documentDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            let receipt = folder.appendingPathComponent("ZXC-smoke-receipt.json")
            try? fm.removeItem(at: receipt)
            var okay = false
            do {
                try await qualify(observations: &observed)
                okay = true
            } catch {
                observed.append("Failure: " + error.localizedDescription)
            }
            let json = try JSONEncoder().encode(Receipt(ok: okay, observations: observed))
            try json.write(to: receipt, options: .atomic)
            print("ZXC render smoke: " + String(decoding: json, as: UTF8.self))
        } catch {
            print("ZXC render smoke receipt failed: \(error)")
        }
    }

    private static func qualify(observations: inout [String]) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ZXC-smoke-"+UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("synthetic-layout.png")
        try fixture(to: source)
        let asset = try await MediaPipeline.importFile(source)
        defer { try? MediaPipeline.discardUncommittedImport(asset) }
        let clip = Clip(assetID: asset.id, sourceDurationTicks: asset.durationTicks)
        guard let detected = try await MediaAnalysis.smartCrop(asset: asset, clip: clip),
              abs(detected.x - 0.025) <= 0.005,
              abs(detected.y - 8.0/180) <= 0.006,
              abs(detected.width - 0.95) <= 0.005,
              abs(detected.height - 164.0/180) <= 0.006 else {
            throw Failure(message: "Smart Crop did not preserve the synthetic 8-pixel bounds.")
        }
        observations.append("Smart Crop: retained 304 × 164 content from 320 × 180.")
        guard let left = UnitRegion(x: 0.025, y: 8.0/180, width: 0.475, height: 164.0/180),
              let right = UnitRegion(x: 0.5, y: 8.0/180, width: 0.475, height: 164.0/180),
              let leftOnly = ClipVisualLayout(primary: left),
              let stacked = ClipVisualLayout(primary: left, webcam: right, cameraFraction: 0.5) else {
            throw Failure(message: "Invalid synthetic source regions.")
        }
        var cropped = clip
        cropped.visualLayout = leftOnly
        let cp = try await MediaPipeline.prepare(Project(assets: [asset], clips: [cropped],
                                                          canvasWidth: 320, canvasHeight: 320))
        let cropURL = root.appendingPathComponent("crop.mp4")
        try await MediaPipeline.export(cp, to: cropURL)
        let cropImage = try await frame(cropURL)
        let center = try pixel(cropImage, x: cropImage.width/2, y: cropImage.height/2)
        guard isRed(center) else {
            throw Failure(message: "Crop center should be red, got \(center).")
        }
        observations.append("Actual crop MP4 center: red \(center).")

        var multi = clip
        multi.visualLayout = stacked
        let prepared = try await MediaPipeline.prepare(Project(assets: [asset], clips: [multi],
                                                               canvasWidth: 320, canvasHeight: 320))
        let multiURL = root.appendingPathComponent("multiview.mp4")
        try await MediaPipeline.export(prepared, to: multiURL)
        let image = try await frame(multiURL)
        let top = try pixel(image, x: image.width/2, y: image.height/4)
        let bottom = try pixel(image, x: image.width/2, y: image.height*3/4)
        guard isGreen(top), isRed(bottom) else {
            throw Failure(message: "MultiView top must be green and bottom red; found \(top), \(bottom).")
        }
        observations.append("Actual MultiView MP4: green top \(top), red bottom \(bottom).")
    }

    private static func fixture(to url: URL) throws {
        guard let ctx = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
                                  bytesPerRow: 320*4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(message: "Cannot allocate fixture.")
        }
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        ctx.setFillColor(red: 0.85, green: 0.04, blue: 0.04, alpha: 1)
        ctx.fill(CGRect(x: 8, y: 8, width: 152, height: 164))
        ctx.setFillColor(red: 0.04, green: 0.8, blue: 0.04, alpha: 1)
        ctx.fill(CGRect(x: 160, y: 8, width: 152, height: 164))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw Failure(message: "Cannot construct synthetic PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure(message: "PNG write failed.") }
    }

    private static func frame(_ url: URL) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        let (image, _) = try await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600))
        return image
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        guard let part = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw Failure(message: "Cannot read verification pixel.")
        }
        var bytes = [UInt8](repeating: 0, count: 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                      CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { throw Failure(message: "Cannot convert verification pixel.") }
        return bytes
    }

    private static func isRed(_ p: [UInt8]) -> Bool {
        Int(p[0]) > Int(p[1]) + 60 && Int(p[0]) > Int(p[2]) + 60 && p[0] > 100
    }
    private static func isGreen(_ p: [UInt8]) -> Bool {
        Int(p[1]) > Int(p[0]) + 60 && Int(p[1]) > Int(p[2]) + 60 && p[1] > 100
    }
}
#endif
