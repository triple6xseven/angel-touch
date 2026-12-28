// SPDX-License-Identifier: MIT
import CoreGraphics
import Foundation

/// A conservative local source sampler for one-tap spot retouch. It is not
/// an ML classifier or inpainting model. Choose a deterministic donor whose
/// surrounding texture resembles the unaffected ring around the target.
/// Only a bounded, straight-alpha color comparison is used for selection;
/// the final patch still comes from pristine source pixels in RetouchRenderer.
enum RetouchSampler {
    private static let maximumSide = 128
    private static let directions = 16
    private static let distances: [CGFloat] = [2.2, 3.2]

    fileprivate struct Color {
        let r: Int
        let g: Int
        let b: Int
        let a: Int

        func difference(_ rhs: Color) -> Double {
            Double(abs(r-rhs.r) + abs(g-rhs.g) + abs(b-rhs.b)) / 3 +
                Double(abs(a-rhs.a)) * 0.5
        }
    }

    /// The bitmap is an upright, bounded crop of the already decoded source.
    /// RGBA8 premultiplied input; the first scanline is the top of the image.
    struct Grid {
        let rgba: [UInt8]
        let width: Int
        let height: Int
        let region: CGRect

        fileprivate func color(at point: CGPoint) -> Color? {
            guard point.x.isFinite, point.y.isFinite, region.contains(point),
                  width > 0, height > 0, width <= RetouchSampler.maximumSide, height <= RetouchSampler.maximumSide,
                  rgba.count == width * height * 4 else { return nil }
            let x = min(width - 1, Int((point.x - region.minX) * CGFloat(width) / region.width))
            let y = min(height - 1, Int((point.y - region.minY) * CGFloat(height) / region.height))
            guard x >= 0, y >= 0 else { return nil }
            let i = (y * width + x) * 4
            let a = Int(rgba[i+3])
            // No invisible pixel color or transparent replacement background
            // is considered a valid donor.
            guard a >= 32 else { return nil }
            func unpremultiply(_ value: UInt8) -> Int { min(255, (Int(value) * 255 + a / 2) / a) }
            return Color(r: unpremultiply(rgba[i]), g: unpremultiply(rgba[i+1]),
                         b: unpremultiply(rgba[i+2]), a: a)
        }
    }

    private static func rasterize(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let success = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let bitmap = CGContext(data: raw.baseAddress, width: width, height: height,
                                         bitsPerComponent: 8, bytesPerRow: width * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                             CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            bitmap.interpolationQuality = .medium
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return success ? bytes : nil
    }

    /// Compute one local search region in upright proxy pixels and decode only
    /// that rectangle; comparison is at most 128 × 128 × 4 bytes, no full-frame
    /// color readback. A larger original is already represented by the 1600px
    /// Studio proxy, but the selected donor is stored in original coordinates.
    static func suggest(image: CGImage, target: CGPoint, radius: Double, softness: Double,
                        originalPixels: CGSize) throws -> RetouchSpot? {
        try Task.checkCancellation()
        guard target.x.isFinite, target.y.isFinite, (0...1).contains(target.x),
              (0...1).contains(target.y), RetouchSpot.radiusRange.contains(radius),
              RetouchSpot.softnessRange.contains(softness), image.width > 0, image.height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let proxy = RetouchSpot.snap(target, to: bounds.size) else { return nil }
        let point = CGPoint(x: proxy.x * bounds.width, y: proxy.y * bounds.height)
        // Do not accept an exact transparent target because locality
        // downsampling mixed opaque neighbors into a tiny alpha hole.
        let pixelRect = CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)
        guard let exact = image.cropping(to: pixelRect),
              let exactRGBA = rasterize(exact, width: 1, height: 1), exactRGBA[3] >= 32 else { return nil }
        let r = max(1, CGFloat(radius) * min(bounds.width, bounds.height))
        let margin = r * 4.8 + 2
        let region = CGRect(x: point.x - margin, y: point.y - margin,
                            width: margin * 2, height: margin * 2).integral.intersection(bounds)
        guard !region.isEmpty, let patch = image.cropping(to: region) else { return nil }
        let scale = min(1, CGFloat(maximumSide) / max(region.width, region.height))
        let w = max(1, Int((region.width * scale).rounded(.down)))
        let h = max(1, Int((region.height * scale).rounded(.down)))
        guard let bytes = rasterize(patch, width: w, height: h) else { return nil }
        try Task.checkCancellation()
        let grid = Grid(rgba: bytes, width: w, height: h, region: region)
        guard let donor = try choose(grid: grid, bounds: bounds, target: point, radius: r),
              let snapped = RetouchSpot.snap(CGPoint(x: donor.x / bounds.width, y: donor.y / bounds.height),
                                             to: originalPixels) else { return nil }
        return RetouchSpot(donor: snapped, target: target, radius: radius, softness: softness)
    }

    /// Candidate order is fixed, independent of timing or prior spot results.
    /// The paired directional and dense interior comparison rejects observed
    /// poor matches. Thin features between samples can still be missed: this
    /// is a heuristic, with manual Sample as the fallback.
    static func choose(grid: Grid, bounds: CGRect, target: CGPoint, radius: CGFloat) throws -> CGPoint? {
        guard radius.isFinite, radius >= 1, bounds.contains(target),
              grid.color(at: target) != nil else { return nil }
        let unit: [CGPoint] = (0..<directions).map {
            let angle = Double($0) * 2 * .pi / Double(directions)
            return CGPoint(x: cos(angle), y: sin(angle))
        }
        func offset(_ p: CGPoint, _ d: CGPoint, _ length: CGFloat) -> CGPoint {
            CGPoint(x: p.x + d.x * length, y: p.y + d.y * length)
        }
        var ring: [(direction: CGPoint, distance: CGFloat, color: Color)] = []
        let ringFactors: [CGFloat] = [1.18, 1.48]
        for factor in ringFactors {
            for d in unit {
                if let color = grid.color(at: offset(target, d, radius * factor)) {
                    ring.append((d, radius * factor, color))
                }
            }
        }
        guard ring.count >= 12 else { return nil }
        func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
        let reference = Color(r: median(ring.map { $0.color.r }), g: median(ring.map { $0.color.g }),
                              b: median(ring.map { $0.color.b }), a: median(ring.map { $0.color.a }))
        // A center plus an inner ring can miss a nearby hair/stripe at the
        // outer disk. Probe a bounded dense lattice throughout the interior.
        var interiorOffsets: [CGPoint] = [.zero]
        for y in -4...4 {
            for x in -4...4 where x != 0 || y != 0 {
                let dx = CGFloat(x) * 0.22, dy = CGFloat(y) * 0.22
                if dx * dx + dy * dy <= 0.9 * 0.9 {
                    interiorOffsets.append(CGPoint(x: dx, y: dy))
                }
            }
        }
        var best: (point: CGPoint, score: Double)?
        for length in distances {
            for d in unit {
                try Task.checkCancellation()
                let candidate = offset(target, d, radius * length)
                let p = CGPoint(x: floor(candidate.x) + 0.5, y: floor(candidate.y) + 0.5)
                // Keep a disjoint donor disk within real source pixels.
                guard hypot(p.x - target.x, p.y - target.y) >= 2 * radius,
                      p.x - radius >= bounds.minX, p.x + radius < bounds.maxX,
                      p.y - radius >= bounds.minY, p.y + radius < bounds.maxY else { continue }
                var ringError = 0.0, worstRingError = 0.0, paired = 0
                for sample in ring {
                    if let color = grid.color(at: offset(p, sample.direction, sample.distance)) {
                        let error = color.difference(sample.color)
                        ringError += error
                        worstRingError = max(worstRingError, error)
                        paired += 1
                    }
                }
                // Do not discard an inconvenient minority at a dark edge or
                // hide mismatches in an otherwise low mean.
                guard paired == ring.count, worstRingError <= 80 else { continue }
                let boundaryError = ringError / Double(paired)
                guard boundaryError <= 38 else { continue }
                // Compare donor interior with the robust surrounding color;
                // a repeated blemish or high-contrast feature is a bad donor.
                let inside = interiorOffsets.map { offset(p, $0, radius) }
                let inner = inside.compactMap { grid.color(at: $0) }
                guard inner.count == inside.count, let center = inner.first,
                      center.difference(reference) <= 45 else { continue }
                let errors = inner.map { $0.difference(reference) }
                let textureError = errors.reduce(0, +) / Double(inner.count)
                guard textureError <= 55, (errors.max() ?? 0) <= 90 else { continue }
                let score = boundaryError + textureError * 0.35 + Double(length - 2.2)
                if let existing = best {
                    if score < existing.score { best = (p, score) }
                } else {
                    best = (p, score)
                }
            }
        }
        return best?.point
    }
}
