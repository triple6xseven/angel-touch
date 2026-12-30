// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreGraphics
import EditingCore

/// Extracts local, low-resolution motion evidence from an existing recording.
/// No model calls, audio decoding, OCR, overlays, game interaction or image
/// persistence. This is a conservative scene-activity heuristic, not a kill or
/// highlight classifier.
enum VideoEvidence {
    private enum Issue: LocalizedError {
        case localFileRequired, invalidRange, tooLong, noVideo, noUsableFrames, cannotRasterize
        var errorDescription: String? {
            switch self {
            case .localFileRequired: return "Choose an existing local video file."
            case .invalidRange: return "The selected source range contains no video."
            case .tooLong: return "Select at most 15 minutes for one highlight scan."
            case .noVideo: return "The selected source has no video track."
            case .noUsableFrames: return "No distinct video frames could be decoded inside the selected range."
            case .cannotRasterize: return "A video frame could not be converted to analysis pixels."
            }
        }
    }

    private struct GrayFrame {
        let width, height: Int
        let luminance: [UInt8]
    }

    private struct Difference {
        let activity: Double
        let broadJump: Bool
    }

    private struct Pending {
        let time: Double
        let precedingTime: Double?
        let difference: Difference?
    }

    private static let widthLimit = 160
    private static let heightLimit = 90

    /// start/duration are in source seconds; returned timestamps are relative to
    /// start (including any leading gap before the asset's video track begins).
    /// At most 3600 seeks, with 4Hz short clips and 2Hz long clips. Keep only the
    /// previous grayscale frame and a pending *scalar* difference observation.
    static func samples(url: URL, start: Double, duration: Double, progress: MediaScanProgressSink? = nil) async throws -> [HighlightSample] {
        try await collect(url: url, start: start, duration: duration, includeDirector: false, progress: progress).samples
    }

    /// The Director admits extra scalar measurements from the same existing
    /// frames. Isolated broad transitions are bracketed, not asserted as
    /// frame-accurate or semantic scene cuts.
    static func directorTrace(url: URL, start: Double, duration: Double,
                              progress: MediaScanProgressSink? = nil) async throws -> DirectorVisualTrace {
        try await collect(url: url, start: start, duration: duration, includeDirector: true, progress: progress)
    }

    private static func collect(url: URL, start: Double, duration: Double, includeDirector: Bool,
                                progress: MediaScanProgressSink?) async throws -> DirectorVisualTrace {
        try Task.checkCancellation()
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true
        else { throw Issue.localFileRequired }
        let end = start + duration
        guard start.isFinite, duration.isFinite, end.isFinite, start >= 0,
              duration > 0, end > start else { throw Issue.invalidRange }
        guard duration <= 900 else { throw Issue.tooLong }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first
        else { throw Issue.noVideo }
        let range = try await track.load(.timeRange)
        let trackEnd = CMTimeRangeGetEnd(range)
        guard range.isValid, range.start.isNumeric, trackEnd.isNumeric,
              range.start.seconds.isFinite, trackEnd.seconds.isFinite
        else { throw Issue.invalidRange }
        let lower = max(start, range.start.seconds)
        let upper = min(end, trackEnd.seconds)
        guard lower < upper else { throw Issue.invalidRange }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: widthLimit, height: heightLimit)
        // The default dynamicRangePolicy is SDR. Do not retain native-size HDR
        // images/buffers for this 8-bit evidence pass.
        defer { generator.cancelAllCGImageGeneration() }

        let rate = duration <= 120 ? 4.0 : 2.0
        let step = 1 / rate
        let count = min(3_600, Int(ceil(duration * rate)))
        var result: [HighlightSample] = []
        result.reserveCapacity(count)
        var previous: (frame: GrayFrame, actual: Double)?
        var pending: Pending?
        var earlierActivity: Double?
        var usable = 0
        var quality: [DirectorVisualTrace.Frame] = []
        var discontinuities: [DirectorVisualTrace.Discontinuity] = []
        if includeDirector { quality.reserveCapacity(count) }

        func emit(_ observation: Pending, following: Difference?) {
            // A broad, isolated transition (for example a cut to a stationary
            // title card/menu) must not manufacture a strong motion cue. Keep
            // moving sequences; leave isolated discontinuities unknown.
            let disposition=DirectorDiscontinuityPolicy.classify(activity:observation.difference?.activity,
                broadJump:observation.difference?.broadJump ?? false,earlierActivity:earlierActivity,
                followingActivity:following?.activity)
            let evidence=disposition.motion
            if includeDirector, disposition == .bracketedDiscontinuity,
               let before=observation.precedingTime,before<observation.time {
                discontinuities.append(.init(before:before,after:observation.time))
            }
            result.append(HighlightSample(time: observation.time, sceneActivity: evidence))
            // Do not count a rejected discontinuity as temporal support for a
            // later transition.
            earlierActivity = evidence
        }

        func breakSequence() {
            if let pending { emit(pending, following: nil) }
            previous = nil; pending = nil; earlierActivity = nil
        }

        var meter = MediaBinProgress(title: "Analyzing motion", total: count, sink: progress)
        for i in 0..<count {
            try Task.checkCancellation()
            meter.report(i)
            // Anchor bins to the edit's requested interval, not to the start
            // of the video track. A delayed or trimmed track stays aligned to
            // the audio evidence timeline.
            let lo = max(lower, start + Double(i) * step)
            let hi = min(upper, start + Double(i + 1) * step)
            guard lo < hi else { continue }
            let target = lo + (hi - lo) / 2
            let requested = CMTime(seconds: target, preferredTimescale: 60_000)
            guard requested.isNumeric, requested.seconds.isFinite else { throw Issue.invalidRange }
            let seek = requested.seconds
            guard seek >= lower, seek < upper else { continue }

            // Restrict approximated seeks both to the selected source range
            // and to a small fraction of a sampling interval. Nearby actual
            // timestamps are measured, never fabricated from request times.
            let before = max(0, min(step * 0.35, seek - lower))
            let after = max(0, min(step * 0.35, upper - seek))
            generator.requestedTimeToleranceBefore = CMTime(seconds: before, preferredTimescale: 60_000)
            generator.requestedTimeToleranceAfter = CMTime(seconds: after, preferredTimescale: 60_000)
            let decoded: (image: CGImage, actualTime: CMTime)
            do {
                decoded = try await withTaskCancellationHandler(operation: {
                    try await generator.image(at: requested)
                }, onCancel: { generator.cancelAllCGImageGeneration() })
            } catch {
                // AVFoundation may surface cancellation as an AVError.
                try Task.checkCancellation()
                breakSequence()
                // Explicit unknown, never inactivity or invented motion.
                result.append(HighlightSample(time: target - start))
                continue
            }
            try Task.checkCancellation()
            let actual = decoded.actualTime.seconds
            guard decoded.actualTime.isNumeric, actual.isFinite,
                  actual >= lower, actual < upper,
                  actual >= seek - before - 1e-4, actual <= seek + after + 1e-4
            else { breakSequence(); continue }

            // Some sparse/VFR recordings yield the same presentation time
            // for multiple requests. Never turn repeated frames into motion
            // evidence or deliver non-monotonic timestamps to the ranker.
            if let previous, actual - previous.actual < 0.001 { breakSequence(); continue }
            let frame = try autoreleasepool { try raster(decoded.image) }
            usable += 1
            if includeDirector {
                var histogram = [Int](repeating: 0, count: 256)
                for byte in frame.luminance { histogram[Int(byte)] += 1 }
                let clipped = histogram[0...5].reduce(0,+) + histogram[250...255].reduce(0,+)
                func quantile(_ q: Double) -> Int {
                    let target = Int(Double(frame.luminance.count - 1) * q)
                    var accumulated = 0
                    for i in histogram.indices {
                        accumulated += histogram[i]
                        if accumulated > target { return i }
                    }
                    return 255
                }
                quality.append(.init(time: actual-start,
                                     clippedLumaFraction: Double(clipped) / Double(frame.luminance.count),
                                     lumaSpread: Double(quantile(0.9)-quantile(0.1))/255))
            }
            let current: Difference?
            if let previous, actual - previous.actual <= 1.6 * step,
               frame.width == previous.frame.width, frame.height == previous.frame.height {
                current = compare(previous.frame, frame)
            } else {
                current = nil
            }
            if let pending { emit(pending, following: current) }
            pending = Pending(time: actual - start,
                              precedingTime: current == nil ? nil : previous.map { $0.actual-start },
                              difference: current)
            previous = (frame, actual)
        }
        try Task.checkCancellation()
        meter.report(count)
        if let pending { emit(pending, following: nil) }
        guard usable > 0 else { throw Issue.noUsableFrames }
        return DirectorVisualTrace(samples: result, frames: quality, discontinuities: discontinuities)
    }

    private static func raster(_ image: CGImage) throws -> GrayFrame {
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= widthLimit, h <= heightLimit
        else { throw Issue.cannotRasterize }
        // 14,400 bytes at the maximum image size. Downsampling is performed
        // by the generator; native media and AVFoundation decoder surfaces
        // may be larger, but application code never retains them.
        var pixels = [UInt8](repeating: 0, count: w * h)
        try pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: w, height: h,
                                      bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { throw Issue.cannotRasterize }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return GrayFrame(width: w, height: h, luminance: pixels)
    }

    private static func compare(_ old: GrayFrame, _ next: GrayFrame) -> Difference? {
        let w = old.width, h = old.height
        // Ignore edge strips commonly occupied by stationary HUDs/letterbox
        // bars. Keep central motion even on portrait footage.
        let left = w / 20, right = w - left, top = h / 12, bottom = h - top
        let cols = min(6, right - left), rows = min(4, bottom - top)
        guard cols >= 3, rows >= 3 else { return nil }

        // Remove a median signed exposure change before measuring motion;
        // a static scene whose brightness changes is not significant motion.
        var histogram = [Int](repeating: 0, count: 511)
        let area = (right - left) * (bottom - top)
        for y in top..<bottom {
            for x in left..<right {
                let i = y * w + x
                histogram[Int(next.luminance[i]) - Int(old.luminance[i]) + 255] += 1
            }
        }
        var cumulative = 0, shift = 0
        for (i, value) in histogram.enumerated() {
            cumulative += value
            if cumulative > area / 2 { shift = i - 255; break }
        }

        // Spatial aggregation discounts isolated HUD/score changes. Clip and
        // ignore subpixel codec noise; use the central 80% of tile activity
        // values rather than the hottest pixel or bounding-box area.
        var tiles: [Double] = []
        tiles.reserveCapacity(cols * rows)
        var large = 0
        for ty in 0..<rows {
            let y0 = top + ty * (bottom - top) / rows
            let y1 = top + (ty + 1) * (bottom - top) / rows
            for tx in 0..<cols {
                let x0 = left + tx * (right - left) / cols
                let x1 = left + (tx + 1) * (right - left) / cols
                var mass = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let i = y * w + x
                        let residual = abs(Int(next.luminance[i]) - Int(old.luminance[i]) - shift)
                        if residual >= 32 { large += 1 }
                        mass += min(64, max(0, residual - 8))
                    }
                }
                tiles.append(Double(mass) / Double(64 * (x1 - x0) * (y1 - y0)))
            }
        }
        tiles.sort()
        let trim = max(1, tiles.count / 10)
        let middle = tiles[trim..<(tiles.count - trim)]
        let activity = min(1, max(0, middle.reduce(0, +) / Double(middle.count)))
        let broadJump = Double(large) / Double(area) >= 0.40 && activity >= 0.24
        return Difference(activity: activity, broadJump: broadJump)
    }
}
