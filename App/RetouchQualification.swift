// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import CoreGraphics
import CoreImage
import EditingCore

/// Native pixel assertions inside the existing PhotoRenderer smoke receipt.
/// A no-op implementation fails the blemish and texture witnesses.
enum RetouchQualification {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { "Retouch qualification: " + detail }
    }

    static func require(_ predicate: Bool, _ detail: String) throws {
        if !predicate { throw Failure(detail: detail) }
    }

    static func bytes(_ image: CGImage) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: image.width * image.height * 4)
        result.withUnsafeMutableBytes { raw in
            if let address = raw.baseAddress {
                context.render(CIImage(cgImage: image), toBitmap: address,
                               rowBytes: image.width * 4,
                               bounds: CGRect(x: 0, y: 0, width: image.width, height: image.height),
                               format: .RGBA8, colorSpace: colorSpace)
            }
        }
        return result
    }

    static func delta(_ lhs: CGImage, _ rhs: CGImage) throws -> Int {
        try require(lhs.width == rhs.width && lhs.height == rhs.height, "different output dimensions")
        let a = bytes(lhs), b = bytes(rhs)
        return zip(a, b).map { abs(Int($0.0) - Int($0.1)) }.max() ?? 0
    }

    static func alphaDelta(_ lhs: CGImage, _ rhs: CGImage) throws -> Int {
        try require(lhs.width == rhs.width && lhs.height == rhs.height, "different output dimensions")
        let a = bytes(lhs), b = bytes(rhs)
        return stride(from: 3, to: a.count, by: 4).map { abs(Int(a[$0]) - Int(b[$0])) }.max() ?? 0
    }

    private static func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: 4)
        result.withUnsafeMutableBytes { raw in
            if let address = raw.baseAddress {
                context.render(CIImage(cgImage: image), toBitmap: address, rowBytes: 4,
                               bounds: CGRect(x: x, y: image.height - 1 - y, width: 1, height: 1),
                               format: .RGBA8, colorSpace: colorSpace)
            }
        }
        return result
    }

    private static func fixture(defect: Bool) throws -> CGImage {
        let w = 128, h = 101
        var rgba = [UInt8]()
        rgba.reserveCapacity(w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let t = (x / 2 + y / 2).isMultiple(of: 2) ? 14 : -14
                var color = x >= 80 ? [22, 25, 30] : [162+t, 116+t, 99+t]
                if defect && abs(x-40) <= 1 && abs(y-50) <= 1 { color = [248, 15, 225] }
                let alpha = y >= 80 ? (x < 15 ? 0 : x < 42 ? 64 : 160) : 255
                rgba.append(contentsOf: color.map { UInt8(($0 * alpha + 127) / 255) })
                rgba.append(UInt8(alpha))
            }
        }
        return try makeImage(rgba, width: w, height: h)
    }

    private static func makeImage(_ rgba: [UInt8], width w: Int, height h: Int) throws -> CGImage {
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: w * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw Failure(detail: "fixture creation") }
        return image
    }

    private static func center(_ x: Int, _ y: Int) -> CGPoint {
        CGPoint(x: (Double(x) + 0.5) / 128, y: (Double(y) + 0.5) / 101)
    }

    private static func spot(_ sx: Int, _ sy: Int, _ tx: Int, _ ty: Int) throws -> RetouchSpot {
        guard let spot = RetouchSpot(donor: center(sx, sy), target: center(tx, ty),
                                     radius: 0.06, softness: 0.35) else { throw Failure(detail: "invalid test spot") }
        return spot
    }

    static func run(renderer: PhotoRenderer) throws -> String {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Retouch-test-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let sourceURL = folder.appendingPathComponent("source.png")
        let exportURL = folder.appendingPathComponent("retouched.png")
        try renderer.writePNG(fixture(defect: true), to: sourceURL)
        let originalBytes = try Data(contentsOf: sourceURL)
        let source = try renderer.load(sourceURL, maxPixelSize: 1600)
        let pristine = try renderer.render(fixture(defect: false), edit: PhotoEdit())
        let before = try renderer.render(source, edit: PhotoEdit())
        let repair = try spot(20, 50, 40, 50)
        let after = try renderer.render(source, edit: PhotoEdit(), retouches: [repair])
        func error(_ image: CGImage) -> Int {
            var total = 0
            for y in 49...51 {
                for x in 39...41 {
                    let actual = pixel(image, x, y), truth = pixel(pristine, x, y)
                    total += zip(actual.prefix(3), truth.prefix(3)).map { abs(Int($0.0) - Int($0.1)) }.reduce(0, +)
                }
            }
            return total
        }
        let originalError = error(before), repairedError = error(after)
        try require(originalError > 500 && repairedError * 5 < originalError, "blemish not removed")
        // The real local proxy crop and search must also repair the artificial
        // blemish without accepting a fully transparent target.
        let dimensions = CGSize(width: source.width, height: source.height)
        guard let automatic = try RetouchSampler.suggest(image: source, target: center(40, 50),
                                                          radius: 0.06, softness: 0.35,
                                                          originalPixels: dimensions) else {
            throw Failure(detail: "auto sampler found no usable nearby texture")
        }
        let autoImage = try renderer.render(source, edit: PhotoEdit(), retouches: [automatic])
        let autoError = error(autoImage)
        try require(autoError * 3 < originalError, "automatic patch did not improve blemish")
        let transparent = try RetouchSampler.suggest(image: source, target: center(5, 86), radius: 0.06,
                                                      softness: 0.35, originalPixels: dimensions)
        try require(transparent == nil, "automatic sampler treated transparent target as visible")
        let nearHair = try RetouchSampler.suggest(image: source, target: center(74, 50), radius: 0.06,
                                                   softness: 0.35, originalPixels: dimensions)
        if let nearHair {
            try require(nearHair.donor.x * dimensions.width < 80, "automatic sampler crossed hard color boundary")
        }
        try qualifySamplerGrid()

        let contrast = abs(Int(pixel(after, 39, 50)[0]) - Int(pixel(after, 40, 50)[0]))
        let trueContrast = abs(Int(pixel(pristine, 39, 50)[0]) - Int(pixel(pristine, 40, 50)[0]))
        try require(trueContrast > 15 && contrast >= trueContrast / 2, "sampled texture flattened")

        // Odd-height fixture centers the defect at row 50 in both memory row
        // conventions; outside and alpha checks cover every pixel.
        let a = bytes(before), b = bytes(after)
        var outsideDelta = 0
        var alphaDelta = 0
        for y in 0..<before.height {
            for x in 0..<before.width {
                let i = (y * before.width + x) * 4
                alphaDelta = max(alphaDelta, abs(Int(a[i+3]) - Int(b[i+3])))
                if hypot(Double(x-40), Double(y-50)) > 7.1 {
                    for channel in 0..<4 {
                        outsideDelta = max(outsideDelta, abs(Int(a[i+channel]) - Int(b[i+channel])))
                    }
                }
            }
        }
        try require(outsideDelta <= 1 && alphaDelta == 0, "outside pixels or alpha changed")

        // Sample close to hair without crossing it, a clipped corner donor,
        // an opaque donor on partially transparent/fully transparent targets.
        let stress = try [spot(54, 50, 74, 50), spot(0, 0, 0, 40),
                          spot(20, 50, 24, 86), spot(20, 50, 5, 86)]
        let stressed = try renderer.render(source, edit: PhotoEdit(), retouches: stress)
        let c = bytes(stressed)
        let stressAlpha = stride(from: 3, to: a.count, by: 4).map { abs(Int(a[$0]) - Int(c[$0])) }.max() ?? 0
        try require(stressAlpha == 0, "clipped/transparent spot altered source alpha")
        try require(pixel(stressed, 82, 50) == pixel(before, 82, 50), "hair boundary changed")
        try require(pixel(stressed, 5, 86)[3] == 0, "transparent hole painted opaque")

        var turned = PhotoEdit()
        turned.quarterTurns = 1
        turned.mirrored = true
        let rotated = try renderer.render(source, edit: turned, retouches: [repair])
        let target = pixel(rotated, 50, 40), expected = pixel(after, 40, 50)
        try require(rotated.width == 101 && rotated.height == 128 &&
                    zip(target, expected).allSatisfy { abs(Int($0.0) - Int($0.1)) <= 1 },
                    "rotation/mirror shifted target")

        try renderer.writePNG(rotated, to: exportURL)
        let decoded = try renderer.load(exportURL, maxPixelSize: 4096)
        let pngDelta = try delta(rotated, decoded)
        let pngAlpha = try Self.alphaDelta(rotated, decoded)
        try require(pngDelta <= 1 && pngAlpha == 0, "decoded PNG disagrees with same-resolution preview")
        try require(try Data(contentsOf: sourceURL) == originalBytes, "original bytes changed")
        try qualifyMapping()
        return "RETOUCH_V1: blemish error \(originalError)→\(repairedError), automatic \(autoError), texture contrast \(contrast), outside max delta \(outsideDelta), alpha delta \(alphaDelta)/\(stressAlpha), rotation, edge, PNG max delta \(pngDelta), PNG alpha delta \(pngAlpha), original bytes unchanged."
    }

    private static func qualifySamplerGrid() throws {
        let w = 100, h = 80
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        var rgba = [UInt8]()
        for _ in 0..<h {
            for x in 0..<w {
                rgba.append(contentsOf: x < 50 ? [162, 116, 99, 255] : [20, 25, 30, 255])
            }
        }
        let grid = RetouchSampler.Grid(rgba: rgba, width: w, height: h, region: bounds)
        let point = CGPoint(x: 44.5, y: 40.5)
        let result = try RetouchSampler.choose(grid: grid, bounds: bounds, target: point, radius: 4)
        guard let result else { throw Failure(detail: "edge-aware sampler refused a clean same-side donor") }
        try require(result.x < 50 && hypot(result.x-point.x, result.y-point.y) >= 8,
                    "sampler crossed hard edge or reused blemish")
        let clear = RetouchSampler.Grid(rgba: [UInt8](repeating: 0, count: rgba.count),
                                         width: w, height: h, region: bounds)
        try require(try RetouchSampler.choose(grid: clear, bounds: bounds, target: point, radius: 4) == nil,
                    "sampler accepted a transparent grid")

        // Narrow minority strip: the old average-only scorer picked dark
        // hair at x=14.7 even though target x=1.5 was skin. Refuse instead.
        var thin = [UInt8]()
        for _ in 0..<101 {
            for x in 0..<128 {
                thin.append(contentsOf: x < 3 ? [162, 116, 99, 255] : [20, 25, 30, 255])
            }
        }
        let thinBounds = CGRect(x: 0, y: 0, width: 128, height: 101)
        let thinGrid = RetouchSampler.Grid(rgba: thin, width: 128, height: 101, region: thinBounds)
        try require(try RetouchSampler.choose(grid: thinGrid, bounds: thinBounds,
                    target: CGPoint(x: 1.5, y: 50.5), radius: 6) == nil, "sampler erased narrow edge")

        // Sparse ring/center scoring missed an actual dark stripe inside
        // the donor disk; make sure the dense interior counterexample fails.
        var stripe = [UInt8]()
        for y in 0..<100 {
            for x in 0..<100 {
                if abs(x-40) <= 1 && abs(y-40) <= 1 { stripe.append(contentsOf: [248, 15, 225, 255]) }
                else if (63...65).contains(x) && (40...41).contains(y) { stripe.append(contentsOf: [20, 25, 30, 255]) }
                else { stripe.append(contentsOf: [162, 116, 99, 255]) }
            }
        }
        let stripeBounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        let stripeGrid = RetouchSampler.Grid(rgba: stripe, width: 100, height: 100, region: stripeBounds)
        guard let clean = try RetouchSampler.choose(grid: stripeGrid, bounds: stripeBounds,
                                                   target: CGPoint(x: 40.5, y: 40.5), radius: 8) else {
            throw Failure(detail: "clean alternate donor not found")
        }
        for y in 40...41 {
            for x in 63...65 {
                try require(hypot(clean.x - (CGFloat(x) + 0.5), clean.y - (CGFloat(y) + 0.5)) >= 8,
                            "sampler cloned a dark stripe")
            }
        }

        // Real CGImage crop/bitmap readback, not a preconstructed grid. An
        // asymmetric horizontal band near the top distinguishes upside-down
        // crop scanlines; the software reference fails when flipped.
        var band = [UInt8]()
        for y in 0..<101 {
            for _ in 0..<128 {
                band.append(contentsOf: y < 18 ? [162, 116, 99, 255] : [20, 25, 30, 255])
            }
        }
        let image = try makeImage(band, width: 128, height: 101)
        guard let top = try RetouchSampler.suggest(image: image, target: center(40, 5),
                                                   radius: 0.04, softness: 0.5,
                                                   originalPixels: CGSize(width: 128, height: 101)) else {
            throw Failure(detail: "asymmetric crop/scanline orientation")
        }
        try require(top.donor.y * 101 + 4.04 < 18, "sampler read wrong horizontal band")
    }

    private static func qualifyMapping() throws {
        let source = CGSize(width: 120, height: 80)
        let image = CGSize(width: 80, height: 120)
        var edit = PhotoEdit()
        edit.quarterTurns = 1
        edit.mirrored = true
        let base = RetouchViewport(view: CGSize(width: 400, height: 300), image: image, zoom: 1, requestedPan: .zero)
        let zoomed = RetouchViewport(view: CGSize(width: 400, height: 300), image: image, zoom: 3,
                                       requestedPan: CGSize(width: 0, height: -80))
        func at(_ view: RetouchViewport) -> CGPoint {
            CGPoint(x: view.area.minX + view.area.width * 0.25, y: view.area.minY + view.area.height * 0.75)
        }
        let point = base.sourcePoint(at(base), edit: edit, source: source, pixels: source)
        let zoomPoint = zoomed.sourcePoint(at(zoomed), edit: edit, source: source, pixels: source)
        let expected = CGPoint(x: 90.5 / 120, y: 20.5 / 80)
        try require(point == expected && zoomPoint == expected, "zoom/pan or rotation changed source pixel")
        try require(base.sourcePoint(CGPoint(x: 5, y: 150), edit: edit, source: source, pixels: source) == nil,
                    "letterbox tap accepted")
        try require(RetouchSpot.snap(CGPoint(x: 1, y: 1), to: source) ==
                    CGPoint(x: 119.5 / 120, y: 79.5 / 80), "last pixel snap")
        try require(RetouchSpot(donor: CGPoint(x: -1, y: 0), target: .zero, radius: 0.03, softness: 0.5) == nil,
                    "invalid spot accepted")
    }

    static func reveal(renderer: PhotoRenderer) throws -> String {
        var gate = MaskRevealGate()
        let old = gate.token
        try require(gate.admits(old), "current reveal rejected")
        gate.setEnabled(false)
        try require(!gate.admits(old), "Reduce Motion did not suppress pending reveal")
        gate.setEnabled(true)
        try require(!gate.admits(old), "stale reveal revived after re-enabling")
        let current = gate.token
        gate.invalidate()
        try require(!gate.admits(current) && gate.admits(gate.token), "navigation did not invalidate pending reveal")
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 80)
        let matte = CIImage(color: .white).cropped(to: CGRect(x: 10, y: 40, width: 22, height: 30))
            .composited(over: CIImage(color: .white).cropped(to: CGRect(x: 70, y: 4, width: 15, height: 20)))
            .composited(over: CIImage(color: .black)).cropped(to: bounds)
        // Real framed mask path; source dimensions differ, so use a simple
        // same-aspect synthetic reference for exactly located coverage.
        let tiny = context.createCGImage(CIImage(color: .red), from: bounds, format: .RGBA8, colorSpace: colorSpace)
        guard let tiny else { throw Failure(detail: "reveal fixture") }
        let frame = try renderer.maskReveal(matte, image: tiny, edit: PhotoEdit())
        try require(frame.fill.width == 100 && frame.fill.height == 80, "reveal geometry")
        try require(pixel(frame.fill, 20, 25)[3] > 30 && pixel(frame.fill, 77, 65)[3] > 30 &&
                    pixel(frame.fill, 50, 40)[3] == 0, "mask islands or empty bridge incorrect")
        try require(pixel(frame.contour, 10, 25)[3] > 40 &&
                    pixel(frame.contour, 20, 25)[3] == 0 &&
                    pixel(frame.contour, 50, 40)[3] == 0, "contour not derived from mask edge")
        let partial = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)).cropped(to: bounds)
        let soft = try renderer.maskReveal(partial, image: tiny, edit: PhotoEdit())
        let softAlpha = pixel(soft.fill, 50, 40)[3]
        try require(softAlpha > 0 && softAlpha < pixel(frame.fill, 20, 25)[3],
                    "soft coverage not preserved")
        let solid = CIImage(color: .white).cropped(to: bounds)
        let solidFrame = try renderer.maskReveal(solid, image: tiny, edit: PhotoEdit())
        try require(bytes(solidFrame.contour).allSatisfy { $0 == 0 }, "uniform mask invented an edge")
        var edit = PhotoEdit()
        edit.quarterTurns = 1
        edit.mirrored = true
        let turned = try renderer.maskReveal(matte, image: tiny, edit: edit)
        try require(turned.fill.width == 80 && turned.fill.height == 100 &&
                    pixel(turned.fill, 25, 20)[3] > 30 && pixel(turned.fill, 40, 50)[3] == 0,
                    "mask orientation incorrect")
        let largerMask = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1024, height: 768))
        let layers = try MaskReveal.layers(largerMask)
        try require(layers.fill.extent.width == 384 && layers.fill.extent.height == 288, "unbounded visualization")
        return "MASK_REVEAL_V1: synthetic selected matte, two islands, empty bridge, contour, uniform and soft masks, mirrored rotation and 384px bound, Reduce Motion and stale-publication gate verified (not Vision model inference)."
    }
}
#endif
