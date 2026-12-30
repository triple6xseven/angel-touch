import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
import ImageIO
import EditingCore

private enum MediaAnalysisIssue: LocalizedError {
    case invalidReference, missing, cannotDecode, cannotRasterize

    var errorDescription: String? {
        switch self {
        case .invalidReference: return "The selected source range is invalid."
        case .missing: return "The original media file is missing."
        case .cannotDecode: return "The original image could not be decoded."
        case .cannotRasterize: return "This frame could not be converted to pixels for analysis."
        }
    }
}

/// Local, non-destructive media analysis. All returned coordinates are relative
/// to the full upright source, NOT the canvas or an existing crop.
@MainActor
enum MediaAnalysis {
    private nonisolated static let maximumDimension = 4096
    private nonisolated static let sampleCount = 7

    /// Returns nil for audio, uncertain borders, or insufficient distinct sample
    /// frames. This is a geometric suggestion, not a proof about unsampled video.
    /// A caller should show the candidate before applying or exporting the crop.
    static func smartCrop(asset: MediaAsset, clip: Clip,
                          progress: MediaScanProgressSink? = nil) async throws -> UnitRegion? {
        guard let url = try localSource(asset, clip: clip) else { return nil }
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { () async throws -> UnitRegion? in
            try Task.checkCancellation()
            switch asset.kind {
            case .image:
                var status = MediaBinProgress(title: "Checking photo borders", total: 1, sink: progress)
                status.report(0)
                let region = try analyzeStill(url)
                status.report(1)
                return region
            case .video:
                return try await analyzeVideo(url, start: clip.sourceStartTicks, duration: clip.sourceDurationTicks,
                                              progress: progress)
            case .audio, .subjectMatte:
                return nil
            }
        }
        let result = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        return result
    }

    /// One upright source image for a region picker. This is intentionally a
    /// thumbnail of the original media, not a crop or composition screenshot.
    static func previewThumbnail(asset: MediaAsset, clip: Clip,
                                 maximumDimension: Int = 1024) async throws -> CGImage? {
        guard let url = try localSource(asset, clip: clip) else { return nil }
        try Task.checkCancellation()
        let limit = min(Self.maximumDimension, max(1, maximumDimension))
        let worker = Task.detached(priority: .userInitiated) { () async throws -> CGImage? in
            try Task.checkCancellation()
            if asset.kind == .image {
                return try autoreleasepool { try uprightImage(url, maxDimension: limit).0 }
            }
            guard let video = try await openVideo(url, start: clip.sourceStartTicks,
                                                  duration: clip.sourceDurationTicks,
                                                  maxDimension: limit) else { return nil }
            defer { video.generator.cancelAllCGImageGeneration() }
            let end = CMTimeRangeGetEnd(video.range)
            let midpoint = video.range.start + CMTimeMultiplyByRatio(video.range.duration, multiplier: 1, divisor: 2)
            // Approximate seek for a UI thumbnail. A decoded midpoint may be
            // represented by a nearby presentation timestamp. Bound this search
            // to the chosen clip interval, and reject any out-of-range timestamp.
            let halfSecond = CMTime(value: 1, timescale: 2)
            let before = midpoint - video.range.start
            let after = end - midpoint
            video.generator.requestedTimeToleranceBefore = min(before, halfSecond)
            video.generator.requestedTimeToleranceAfter = min(after, halfSecond)
            let frame = try await video.generator.image(at: midpoint)
            try Task.checkCancellation()
            guard frame.actualTime.isNumeric, frame.actualTime >= video.range.start,
                  frame.actualTime < end, frame.image.width <= limit, frame.image.height <= limit else { return nil }
            return frame.image
        }
        let result = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: { worker.cancel() })
        try Task.checkCancellation()
        return result
    }

    private static func localSource(_ asset: MediaAsset, clip: Clip) throws -> URL? {
        let sourceEnd = clip.sourceStartTicks.addingReportingOverflow(clip.sourceDurationTicks)
        guard asset.id == clip.assetID,
              clip.sourceStartTicks >= 0, clip.sourceDurationTicks > 0,
              !sourceEnd.overflow, sourceEnd.partialValue <= asset.durationTicks else {
            throw MediaAnalysisIssue.invalidReference
        }
        guard asset.kind != .audio else { return nil }
        let url = try MediaPipeline.mediaURL(for: asset)
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw MediaAnalysisIssue.missing
        }
        return url
    }

    /// Same geometric detector used by timeline Smart Crop and Photo Studio.
    nonisolated static func analyzeStill(_ url: URL) throws -> UnitRegion? {
        try autoreleasepool {
            let (image, resized) = try uprightImage(url, maxDimension: maximumDimension)
            try Task.checkCancellation()
            let detection = try detect(image)
            try Task.checkCancellation()
            return normalized(detection, extraPixels: resized ? 2 : 0)
        }
    }

    /// One actual raster for batch detection AND lossless PNG cropping.
    /// Automatic batch output never silently uses a downscaled proxy.
    nonisolated static func exactStillBorderCrop(_ url: URL) throws -> (CGImage, SmartCropResult) {
        let (image, resized) = try uprightImage(url, maxDimension: maximumDimension)
        guard !resized else { throw MediaAnalysisIssue.cannotDecode }
        try Task.checkCancellation()
        return (image, try detect(image))
    }

    /// ImageIO decodes a bounded thumbnail directly and applies EXIF transforms
    /// (rotation AND mirroring). For images <= the limit it retains full native
    /// pixel dimensions, unlike the 1080p-class still proxy used for playback.
    private nonisolated static func uprightImage(_ url: URL, maxDimension: Int) throws -> (CGImage, Bool) {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            throw MediaAnalysisIssue.cannotDecode
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width > 0, image.height > 0,
              image.width <= maxDimension, image.height <= maxDimension else {
            throw MediaAnalysisIssue.cannotDecode
        }
        // Compare both dimensions independent of EXIF's axis rotation. If the
        // exact source resolution is unknown, assume resampling occurred.
        let resized: Bool
        if let width, let height {
            resized = max(width, height) != max(image.width, image.height)
                || min(width, height) != min(image.width, image.height)
        } else {
            resized = true
        }
        return (image, resized)
    }

    private nonisolated static func openVideo(_ url: URL, start: Int64, duration: Int64,
                                               maxDimension: Int) async throws -> (generator: AVAssetImageGenerator,
                                                                                 range: CMTimeRange, display: CGRect)? {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let selected = CMTimeRange(start: CMTime(value: start, timescale: Project.timescale),
                                   duration: CMTime(value: duration, timescale: Project.timescale))
        let actual = try await track.load(.timeRange)
        let portion = CMTimeRangeGetIntersection(selected, otherRange: actual)
        guard portion.isValid, portion.duration.isNumeric, portion.start.isNumeric,
              portion.duration > .zero else { return nil }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let display = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard display.width.isFinite, display.height.isFinite, display.width > 0, display.height > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        return (generator, portion, display)
    }

    private nonisolated static func analyzeVideo(_ url: URL, start: Int64, duration: Int64,
                                                        progress: MediaScanProgressSink?) async throws -> UnitRegion? {
        guard let video = try await openVideo(url, start: start, duration: duration,
                                              maxDimension: maximumDimension) else { return nil }
        let generator = video.generator, portion = video.range, display = video.display
        let end = CMTimeRangeGetEnd(portion)

        // Sampling at the center of each time bin with frame-accurate seeking
        // avoids selecting frames outside the clip or preferentially at keyframes.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        defer { generator.cancelAllCGImageGeneration() }
        var timestamps: [CMTime] = []
        var detections: [SmartCropResult] = []
        var resized = false
        var status = MediaBinProgress(title: "Checking video border samples", total: sampleCount, sink: progress)
        status.report(0)
        for i in 0..<sampleCount {
            try Task.checkCancellation()
            // Count visited source-time bins, not a predicted runtime. On an
            // uncertain sample we stop conservatively instead of faking 100%.
            defer { status.report(i + 1) }
            let offset = CMTimeMultiplyByRatio(portion.duration,
                                               multiplier: Int32(2 * i + 1), divisor: Int32(2 * sampleCount))
            let time = portion.start + offset
            guard time.isNumeric, time >= portion.start, time < end else { continue }
            // Decode sequentially; only the compact detection and actual timestamp
            // survive each iteration. No array of CGImages/video frames is retained.
            let frame = try await generator.image(at: time)
            try Task.checkCancellation()
            guard frame.actualTime.isNumeric, frame.actualTime >= portion.start,
                  frame.actualTime < end else { return nil }
            if timestamps.contains(where: { CMTimeCompare($0, frame.actualTime) == 0 }) { continue }
            let image = frame.image
            let detection = try autoreleasepool { try detect(image) }
            try Task.checkCancellation()
            // A single uncertain sampled frame prevents crop on the entire video.
            guard detection.didCrop else { return nil }
            resized = resized || abs(display.width - CGFloat(image.width)) > 0.5
                || abs(display.height - CGFloat(image.height)) > 0.5
            timestamps.append(frame.actualTime)
            detections.append(detection)
        }
        return normalized(SmartCrop.consensus(detections), extraPixels: resized ? 2 : 0)
    }

    nonisolated static func detect(_ image: CGImage, allowColoredBorders: Bool = false) throws -> SmartCropResult {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= maximumDimension, h <= maximumDimension else {
            throw MediaAnalysisIssue.cannotRasterize
        }
        let rowLength = w * 4
        // At most 64 MiB of temporary RGBA pixels. The image's decoder/cache may
        // allocate additional memory, but analysis never loads all movie data.
        var pixels = [UInt8](repeating: 0, count: rowLength * h)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        try pixels.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: rowLength, space: space, bitmapInfo: bitmapInfo) else {
                throw MediaAnalysisIssue.cannotRasterize
            }
            // CGImage and standalone bitmap context have matching raster row
            // order; this is NOT a UIKit view context. Do not apply a second
            // vertical flip after the display/EXIF transform. Memory is RGBA,
            // and its first row is the top of the upright image.
            // Premultiplication preserves opaque RGB and clear alpha; SmartCrop
            // only classifies opaque color or effectively transparent pixels.
            context.interpolationQuality = .none
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return SmartCrop.detect(rgba: pixels, width: w, height: h, bytesPerRow: rowLength, allowColoredBorders: allowColoredBorders)
    }

    private nonisolated static func normalized(_ result: SmartCropResult, extraPixels: Int) -> UnitRegion? {
        guard result.didCrop, let rect = result.rect, result.sourceWidth > 0, result.sourceHeight > 0 else { return nil }
        let w = result.sourceWidth, h = result.sourceHeight
        // Protect against subpixel resampling ambiguity for >4K originals and
        // aperture/display size mismatches. Tiny outliers in a downsampled image
        // cannot be guaranteed to survive, so this remains a preview suggestion.
        let left = max(0, rect.x - extraPixels), top = max(0, rect.y - extraPixels)
        let right = min(w, rect.x + rect.width + extraPixels)
        let bottom = min(h, rect.y + rect.height + extraPixels)
        guard left > 0 || top > 0 || right < w || bottom < h else { return nil }
        let x = Double(left) / Double(w), y = Double(top) / Double(h)
        return UnitRegion(x: x, y: y,
                          width: min(1 - x, Double(right - left) / Double(w)),
                          height: min(1 - y, Double(bottom - top) / Double(h)))
    }
}
