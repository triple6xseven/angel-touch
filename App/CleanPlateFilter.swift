import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import EditingCore

/// Own only a copied patch, not a retained full-size decoded reference frame.
/// The rectangle is in raw source top-left pixels, independent of clip crop.
struct CleanPlatePatch: @unchecked Sendable {
    let image: CGImage
    let rect: CGRect
    let sourceSize: CGSize
    var pixelCount: Int { image.width * image.height }
}

enum CleanPlateFilter {
    enum Issue: LocalizedError {
        case geometry, frame, budget
        var errorDescription: String? {
            switch self {
            case .geometry: return "Background repair requires matching raw frame dimensions."
            case .frame: return "The selected clean reference frame could not be decoded."
            case .budget: return "Background repair exceeds the local patch budget. Use a smaller region or fewer unique reference frames."
            }
        }
    }

    static let maximumTotalPixels = 8 * 1024 * 1024
    static let maximumPatches = 8

    static func makePatch(_ reference: CGImage, region: UnitRegion, remainingPixels: Int = maximumTotalPixels) throws -> CleanPlatePatch {
        let size = CGSize(width: reference.width, height: reference.height)
        guard reference.width > 0, reference.height > 0, reference.width <= 4096, reference.height <= 4096
        else { throw Issue.geometry }
        let rect = CGRect(x: CGFloat(region.x) * size.width, y: CGFloat(region.y) * size.height,
                          width: CGFloat(region.width) * size.width, height: CGFloat(region.height) * size.height)
            .integral.intersection(CGRect(origin: .zero, size: size))
        guard !rect.isEmpty, !rect.isNull, let w = Int(exactly: Double(rect.width)),
              let h = Int(exactly: Double(rect.height)), w > 0, h > 0,
              w * h <= remainingPixels else { throw Issue.budget }
        // Copy the cropped pixels into a standalone context. CGImage.cropping
        // alone can retain the complete decoded frame.
        guard let cropped = reference.cropping(to: rect),
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: color,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                  CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Issue.geometry }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let image = context.makeImage() else { throw Issue.geometry }
        return CleanPlatePatch(image: image, rect: rect, sourceSize: size)
    }

    @MainActor static func load(asset: AVURLAsset, plate: CleanPlate, size: CGSize,
                                remainingPixels: Int) async throws -> CleanPlatePatch {
        guard size.width > 0, size.height > 0, size.width <= 4096, size.height <= 4096 else { throw Issue.geometry }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.apertureMode = .encodedPixels
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)
        defer { generator.cancelAllCGImageGeneration() }
        let time = CMTime(value: plate.referenceSourceTick, timescale: Project.timescale)
        let (image, actual) = try await generator.image(at: time)
        try Task.checkCancellation()
        guard actual.isNumeric, abs(CMTimeSubtract(actual, time).seconds) <= 0.051,
              CGSize(width: image.width, height: image.height) == size else { throw Issue.frame }
        return try makePatch(image, region: plate.region, remainingPixels: remainingPixels)
    }

    static func apply(_ original: CIImage, patch: CleanPlatePatch) throws -> CIImage {
        guard original.extent.size == patch.sourceSize, original.extent.origin == .zero
        else { throw Issue.geometry }
        // CI's origin is bottom left; the chosen raw frame is top left.
        let x = patch.rect.minX, y = patch.sourceSize.height - patch.rect.maxY
        let image = CIImage(cgImage: patch.image).transformed(by: CGAffineTransform(translationX: x, y: y))
        return image.composited(over: original).cropped(to: original.extent)
    }
}
