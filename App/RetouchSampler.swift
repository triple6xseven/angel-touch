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
    private static let maximumDiskSide = 540
    private static let maximumVerifiedCandidates = 3
    private static let directions = 16
    private static let distances: [CGFloat] = [2.2, 3.2]

    fileprivate struct Color {
        let r: Int
        let g: Int
        let b: Int
        let a: Int

        static func rgba(_ bytes: [UInt8], index i: Int) -> Color? {
            let a = Int(bytes[i+3])
            guard a >= 32 else { return nil }
            func unpremultiply(_ value: UInt8) -> Int { min(255, (Int(value) * 255 + a / 2) / a) }
            return Color(r: unpremultiply(bytes[i]), g: unpremultiply(bytes[i+1]),
                         b: unpremultiply(bytes[i+2]), a: a)
        }

        var luma: Double { RetouchLightMatch.luminance(r: r, g: g, b: b) }
        var peak: Double { RetouchLightMatch.linear(max(r, max(g, b))) }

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
            return Color.rgba(rgba, index: (y * width + x) * 4)
        }
        /// Scan all actual cells in the candidate disk, not just sparse probes.
        /// Three contiguous severe outliers horizontally or vertically reject
        /// a stripe; isolated pores/highlights do not reject the whole donor.
        /// The observed peak includes even isolated highlights for light gain.
        fileprivate func assessDisk(center: CGPoint, radius: CGFloat, reference: Color) throws -> Double? {
            guard width > 0, height > 0,
                  width <= RetouchSampler.maximumDiskSide, height <= RetouchSampler.maximumDiskSide,
                  rgba.count == width * height * 4, radius.isFinite, radius >= 1,
                  center.x.isFinite, center.y.isFinite, !region.isEmpty, !region.isInfinite, !region.isNull,
                  region.width.isFinite, region.height.isFinite else { return nil }
            let stepX = region.width / CGFloat(width), stepY = region.height / CGFloat(height)
            let x0 = max(0, Int(floor((center.x-radius-region.minX)/stepX)))
            let x1 = min(width-1, Int(floor((center.x+radius-region.minX)/stepX)))
            let y0 = max(0, Int(floor((center.y-radius-region.minY)/stepY)))
            let y1 = min(height-1, Int(floor((center.y+radius-region.minY)/stepY)))
            guard x0 <= x1, y0 <= y1 else { return nil }
            var vertical = [Int](repeating: 0, count: x1-x0+1)
            var peak = 0.0, count = 0
            let r2 = radius * radius
            for y in y0...y1 {
                try Task.checkCancellation()
                var horizontal = 0
                for x in x0...x1 {
                    let dx = region.minX + (CGFloat(x)+0.5)*stepX - center.x
                    let dy = region.minY + (CGFloat(y)+0.5)*stepY - center.y
                    let column = x-x0
                    guard dx*dx + dy*dy <= r2 else {
                        horizontal = 0; vertical[column] = 0
                        continue
                    }
                    count += 1
                    let c = Color.rgba(rgba, index: (y*width+x)*4)
                    if let c { peak = max(peak, c.peak) }
                    if c.map({ $0.difference(reference) > 90 }) ?? true {
                        horizontal += 1; vertical[column] += 1
                        if horizontal >= 3 || vertical[column] >= 3 { return nil }
                    } else {
                        horizontal = 0; vertical[column] = 0
                    }
                }
            }
            return count > 0 ? peak : nil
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

    /// Compute one local search region in upright source-decode pixels and read only
    /// that rectangle; comparison is at most 128 × 128 × 4 bytes, no full-frame
    /// color readback for ranking. For committed Auto taps the lab supplies
    /// the export-resolution decode when available; at most three finalist
    /// disks are checked at actual pixels, with a bounded per-disk bitmap.
    static func suggest(image: CGImage, target: CGPoint, radius: Double, softness: Double,
                        originalPixels: CGSize, matchLighting: Bool = true,
                        avoiding: [RetouchTarget] = []) throws -> RetouchSpot? {
        try Task.checkCancellation()
        guard target.x.isFinite, target.y.isFinite, (0...1).contains(target.x),
              (0...1).contains(target.y), RetouchSpot.radiusRange.contains(radius),
              RetouchSpot.softnessRange.contains(softness), avoiding.count <= RetouchSpot.limit + RetouchStroke.maximum - 1,
              image.width > 0, image.height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let proxy = RetouchSpot.snap(target, to: bounds.size) else { return nil }
        let point = CGPoint(x: proxy.x * bounds.width, y: proxy.y * bounds.height)
        // Do not accept an exact transparent target because locality
        // downsampling mixed opaque neighbors into a tiny alpha hole.
        let pixelRect = CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)
        guard let exact = image.cropping(to: pixelRect),
              let exactRGBA = rasterize(exact, width: 1, height: 1), exactRGBA[3] >= 32 else { return nil }
        let r = max(1, CGFloat(radius) * min(bounds.width, bounds.height))
        let exclusions = avoiding.compactMap { target -> Disk? in
            guard let snapped = RetouchSpot.snap(target.point, to: bounds.size) else { return nil }
            return Disk(center: CGPoint(x: snapped.x * bounds.width, y: snapped.y * bounds.height),
                        radius: max(1, CGFloat(target.radius) * min(bounds.width, bounds.height)))
        }
        guard exclusions.count == avoiding.count else { return nil }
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
        guard let donor = try search(grid: grid, bounds: bounds, target: point, radius: r,
                                     matchLighting: matchLighting, avoiding: exclusions, verify: { center, reference in
            try verifyDisk(image: image, center: center, radius: r, reference: reference)
        }),
              let snapped = RetouchSpot.snap(CGPoint(x: donor.point.x / bounds.width, y: donor.point.y / bounds.height),
                                             to: originalPixels) else { return nil }
        return RetouchSpot(donor: snapped, target: target, radius: radius, softness: softness, lightGain: donor.lightGain,
                           automatic: true, matchesLighting: matchLighting)
    }

    private static func verifyDisk(image: CGImage, center: CGPoint, radius: CGFloat, reference: Color) throws -> Double? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = CGRect(x: center.x-radius, y: center.y-radius,
                          width: 2*radius, height: 2*radius).integral.intersection(bounds)
        guard !rect.isEmpty, !rect.isNull, !rect.isInfinite,
              rect.width.isFinite, rect.height.isFinite else { return nil }
        let w = Int(rect.width), h = Int(rect.height)
        guard w > 0, h > 0, w <= maximumDiskSide, h <= maximumDiskSide,
              let patch = image.cropping(to: rect),
              let bytes = rasterize(patch, width: w, height: h) else { return nil }
        return try Grid(rgba: bytes, width: w, height: h, region: rect)
            .assessDisk(center: center, radius: radius, reference: reference)
    }

#if DEBUG
    static func qualifiesDisk(image: CGImage, center: CGPoint, radius: CGFloat,
                              referenceRGB: [UInt8]) throws -> Bool {
        guard referenceRGB.count == 4 else { return false }
        let reference = Color(r: Int(referenceRGB[0]), g: Int(referenceRGB[1]),
                              b: Int(referenceRGB[2]), a: Int(referenceRGB[3]))
        return try verifyDisk(image: image, center: center, radius: radius, reference: reference) != nil
    }
#endif

    /// Candidate order is fixed, independent of timing or prior spot results.
    /// The paired directional and dense interior comparison rejects observed
    /// poor matches. Thin features between samples can still be missed: this
    /// is a heuristic, with manual Sample as the fallback.
    static func choose(grid: Grid, bounds: CGRect, target: CGPoint, radius: CGFloat) throws -> CGPoint? {
        try chooseMatch(grid: grid, bounds: bounds, target: target, radius: radius, matchLighting: false)?.point
    }

    struct Match {
        let point: CGPoint
        let lightGain: Double
    }

    /// Exclusions are converted once into the source decode coordinates.
    struct Disk {
        let center: CGPoint
        let radius: CGFloat
    }

    static func chooseMatch(grid: Grid, bounds: CGRect, target: CGPoint, radius: CGFloat,
                            matchLighting: Bool = true, avoiding: [Disk] = []) throws -> Match? {
        try search(grid: grid, bounds: bounds, target: target, radius: radius,
                   matchLighting: matchLighting, avoiding: avoiding, verify: nil)
    }

    private struct Candidate {
        let point: CGPoint
        let score: Double
        let ordinal: Int
        let ratios: [Double]
        let coarsePeak: Double
    }

    private static func search(grid: Grid, bounds: CGRect, target: CGPoint, radius: CGFloat,
                               matchLighting: Bool, avoiding: [Disk],
                               verify: ((CGPoint, Color) throws -> Double?)?) throws -> Match? {
        guard radius.isFinite, radius >= 1, bounds.contains(target),
              avoiding.count <= RetouchSpot.limit + RetouchStroke.maximum - 1,
              avoiding.allSatisfy({ $0.center.x.isFinite && $0.center.y.isFinite &&
                  $0.radius.isFinite && $0.radius >= 1 }),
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
        var candidates: [Candidate] = []
        for length in distances {
            for d in unit {
                try Task.checkCancellation()
                let candidate = offset(target, d, radius * length)
                let p = CGPoint(x: floor(candidate.x) + 0.5, y: floor(candidate.y) + 0.5)
                // Keep a disjoint donor disk within real source pixels.
                guard hypot(p.x - target.x, p.y - target.y) >= 2 * radius,
                      p.x - radius >= bounds.minX, p.x + radius < bounds.maxX,
                      p.y - radius >= bounds.minY, p.y + radius < bounds.maxY,
                      avoiding.allSatisfy({ hypot(p.x-$0.center.x, p.y-$0.center.y) >= radius+$0.radius })
                else { continue }
                var ringError = 0.0, worstRingError = 0.0, paired = 0
                var ratios: [Double] = []
                for sample in ring {
                    if let color = grid.color(at: offset(p, sample.direction, sample.distance)) {
                        let error = color.difference(sample.color)
                        ringError += error
                        worstRingError = max(worstRingError, error)
                        paired += 1
                        if matchLighting, let ratio = RetouchLightMatch.ratio(target: sample.color.luma,
                            donor: color.luma, targetAlpha: sample.color.a, donorAlpha: color.a) {
                            ratios.append(ratio)
                        }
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
                candidates.append(Candidate(point: p, score: score, ordinal: candidates.count,
                                            ratios: ratios, coarsePeak: inner.map(\.peak).max() ?? 1))
            }
        }
        // Stable ordering, then verify only a few candidates at real pixel
        // resolution. A failed disk does not silently become the fallback.
        candidates.sort { $0.score == $1.score ? $0.ordinal < $1.ordinal : $0.score < $1.score }
        for candidate in candidates.prefix(maximumVerifiedCandidates) {
            try Task.checkCancellation()
            let peak: Double?
            if let verify {
                peak = try verify(candidate.point, reference)
            } else {
                peak = try grid.assessDisk(center: candidate.point, radius: radius, reference: reference)
            }
            guard let peak else { continue }
            // Tone matching cannot make a candidate admissible or change
            // the chosen donor; it only adjusts a qualifying patch.
            let lightGain = matchLighting ? RetouchLightMatch.gain(
                ratios: candidate.ratios, sampleCount: ring.count,
                donorPeak: max(peak, candidate.coarsePeak)
            ) : 1
            return Match(point: candidate.point, lightGain: lightGain)
        }
        return nil
    }
}
