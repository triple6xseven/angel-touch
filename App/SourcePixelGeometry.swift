import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import ImageIO
import EditingCore

/// The pixel grid of an original, upright media source. Do not infer this
/// grid from the thumbnail, player frame, canvas or generated still proxy.
@MainActor
enum SourcePixelGeometry {
    static func dimensions(for asset: MediaAsset) async throws -> EditingSize? {
        guard asset.kind != .audio else { return nil }
        let url = try MediaPipeline.mediaURL(for: asset)
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let task = Task.detached(priority: .userInitiated) { () async throws -> EditingSize? in
            try Task.checkCancellation()
            if asset.kind == .image {
                return imageDimensions(at: url)
            }
            return try await videoDimensions(at: url)
        }
        let size = try await withTaskCancellationHandler(operation: {
            try await task.value
        }, onCancel: { task.cancel() })
        try Task.checkCancellation()
        return size
    }

    private nonisolated static func imageDimensions(at url: URL) -> EditingSize? {
        // Metadata only: reading a high-resolution photograph must not allocate
        // a full frame just to know its pixel dimensions.
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawH = props[kCGImagePropertyPixelHeight] as? NSNumber,
              let w = pixelCount(rawW.doubleValue), let h = pixelCount(rawH.doubleValue)
        else { return nil }
        // This is the same ImageIO index and orientation convention as
        // MediaAnalysis.previewThumbnail and the still-movie import path.
        let orientation: Int
        if let value = props[kCGImagePropertyOrientation] {
            guard let number = value as? NSNumber,
                  let code = Int(exactly: number.doubleValue), (1...8).contains(code) else { return nil }
            orientation = code
        } else {
            orientation = 1
        }
        // EXIF orientations 5–8 exchange axes, including reflected rotations.
        return orientation >= 5 ? EditingSize(width: h, height: w) : EditingSize(width: w, height: h)
    }

    private nonisolated static func videoDimensions(at url: URL) async throws -> EditingSize? {
        let movie = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await movie.loadTracks(withMediaType: .video).first else { return nil }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let formats = try await track.load(.formatDescriptions)
        try Task.checkCancellation()
        guard let w = pixelCount(Double(size.width)), let h = pixelCount(Double(size.height)),
              !formats.isEmpty, let swapped = swappedAxes(transform) else { return nil }

        // Match the native renderer's square-pixel, clean-aperture coordinate
        // contract. Also reject shifting aperture origins, fractional sample
        // grids and changing encoded dimensions rather than claim precision.
        func near(_ a: CGSize, _ b: CGSize) -> Bool {
            abs(a.width - b.width) <= 1e-6 && abs(a.height - b.height) <= 1e-6
        }
        var firstAperture: CGRect?
        var firstEncoded: CGSize?
        for format in formats {
            guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video else { return nil }
            let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
            let encoded = CMVideoFormatDescriptionGetDimensions(format)
            let encodedSize = CGSize(width: Int(encoded.width), height: Int(encoded.height))
            let presented = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: true, useCleanAperture: true)
            let raw = CMVideoFormatDescriptionGetPresentationDimensions(
                format, usePixelAspectRatio: false, useCleanAperture: true)
            guard encoded.width > 0, encoded.height > 0,
                  near(aperture.size, size), near(raw, size), near(presented, raw),
                  aperture.minX.isFinite, aperture.minY.isFinite,
                  abs(aperture.minX.rounded() - aperture.minX) <= 1e-6,
                  abs(aperture.minY.rounded() - aperture.minY) <= 1e-6,
                  aperture.minX >= -1e-6, aperture.minY >= -1e-6,
                  aperture.maxX <= encodedSize.width + 1e-6,
                  aperture.maxY <= encodedSize.height + 1e-6
            else { return nil }
            if let prior = firstAperture {
                guard let priorEncoded = firstEncoded, prior == aperture, priorEncoded == encodedSize else { return nil }
            } else {
                firstAperture = aperture
                firstEncoded = encodedSize
            }
        }
        return swapped ? EditingSize(width: h, height: w) : EditingSize(width: w, height: h)
    }

    private nonisolated static func pixelCount(_ value: Double) -> Int? {
        // Real source dimensions are safely within this limit; rejecting
        // corrupted, absurd metadata avoids misleading fractional edge labels.
        guard let n = Int(exactly: value), n > 0, n <= 1_000_000 else { return nil }
        return n
    }

    private nonisolated static func swappedAxes(_ transform: CGAffineTransform) -> Bool? {
        guard [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty]
            .allSatisfy(\.isFinite) else { return nil }
        func snap(_ v: CGFloat) -> CGFloat? {
            let n = v.rounded()
            return abs(v - n) <= 1e-6 && abs(n) <= 1 ? n : nil
        }
        guard let a = snap(transform.a), let b = snap(transform.b),
              let c = snap(transform.c), let d = snap(transform.d),
              abs(a) + abs(c) == 1, abs(b) + abs(d) == 1,
              abs(a) + abs(b) == 1, abs(c) + abs(d) == 1 else { return nil }
        // All eight right-angle/mirror permutations preserve an integral grid;
        // any global translation cancels when normalized display bounds are used.
        return a == 0
    }
}
