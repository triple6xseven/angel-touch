// SPDX-License-Identifier: MIT
#if DEBUG
import Foundation
import Darwin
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

    private static func fixture(defect: Bool, secondary: Bool = false) throws -> CGImage {
        let w = 128, h = 101
        var rgba = [UInt8]()
        rgba.reserveCapacity(w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let t = (x / 2 + y / 2).isMultiple(of: 2) ? 14 : -14
                var color = x >= 80 ? [22, 25, 30] : [162+t, 116+t, 99+t]
                if (defect && abs(x-40) <= 1 && abs(y-50) <= 1) || (secondary && x == 49 && y == 48) {
                    color = [248, 15, 225]
                }
                let alpha = y >= 80 ? (x < 15 ? 0 : x < 42 ? 64 : 160) : 255
                rgba.append(contentsOf: color.map { UInt8(($0 * alpha + 127) / 255) })
                rgba.append(UInt8(alpha))
            }
        }
        return try makeImage(rgba, width: w, height: h)
    }

    /// Small disposable native source for the actual asynchronous session
    /// batch/history test. Two known defects, one possible guarded donor.
    static func groupFixture() throws -> PickerOwnedFile {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Retouch-group-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = PickerOwnedFile(url: folder.appendingPathComponent("fixture.png"), directory: folder)
        try PhotoRenderer().writePNG(fixture(defect: true, secondary: true), to: file.url)
        return file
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
        let stressWithLight: [RetouchSpot] = try stress.map { item in
            guard let adjusted = RetouchSpot(donor: item.donor, target: item.target, radius: item.radius,
                                             softness: item.softness, lightGain: 1.12) else {
                throw Failure(detail: "alpha light spot")
            }
            return adjusted
        }
        let stressed = try renderer.render(source, edit: PhotoEdit(), retouches: stressWithLight)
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
        try qualifyStrokeSpacing()
        let light = try qualifyLight(renderer: renderer)
        let scale = try qualifyScale(renderer: renderer, folder: folder)
        let detail = try qualifyDetail(renderer: renderer, folder: folder)
        return "RETOUCH_V1: blemish error \(originalError)→\(repairedError), automatic \(autoError), texture contrast \(contrast), outside max delta \(outsideDelta), alpha delta \(alphaDelta)/\(stressAlpha), rotation, edge, PNG max delta \(pngDelta), PNG alpha delta \(pngAlpha), original bytes unchanged; STROKE_GEOMETRY_V1 seven source-spaced centers, scale/event density and bounds; BATCH_CAPACITY_V1 refusal versus capacity skips, retry and Sample eligibility. | \(light) | \(scale) | \(detail)"
    }

    /// Native exposure parity against a known clean target at a different
    /// light level. A clone-only implementation fails the improvement check.
    private static func qualifyLight(renderer: PhotoRenderer) throws -> String {
        let correct = 1.12
        let ratios = [Double](repeating: correct, count: 15) + [0.55]
        let gain = RetouchLightMatch.gain(ratios: ratios, sampleCount: 16, donorPeak: 0.55)
        try require(abs(gain-correct) < 0.0001, "robust exposure ratio biased by outlier")
        let ambiguous = [Double](repeating: 0.8, count: 8) + [Double](repeating: 1.25, count: 8)
        try require(RetouchLightMatch.gain(ratios: ambiguous, sampleCount: 16, donorPeak: 0.5) == 1,
                    "ambiguous illumination was changed")
        let clipped = RetouchLightMatch.gain(ratios: [Double](repeating: 1.18, count: 16),
                                             sampleCount: 16, donorPeak: 0.97)
        try require(clipped >= 1 && clipped * 0.97 <= 0.98, "highlight headroom exceeded")
        try require(RetouchLightMatch.ratio(target: 0.2, donor: 0.1, targetAlpha: 64, donorAlpha: 255) == nil,
                    "unreliable transparent exposure used")
        try require(RetouchLightMatch.gain(ratios: [Double](repeating: 1.1, count: 8),
                                          sampleCount: 16, donorPeak: 0.5) == 1, "small sample accepted")

        func brighter(_ value: Int) -> UInt8 {
            let v = min(1, correct * RetouchLightMatch.linear(value))
            let encoded = v <= 0.0031308 ? 12.92*v : 1.055*pow(v, 1/2.4)-0.055
            return UInt8((encoded*255).rounded())
        }
        // The only viable donor is a separate, slightly darker patch. The
        // lighting toggle must not alter donor selection, only stored gain.
        let w = 100, h = 100
        var pairedGrid = [UInt8]()
        for y in 0..<h {
            for x in 0..<w {
                let t = hypot(Double(x)-40, Double(y)-50)
                let d = hypot(Double(x)-66, Double(y)-50)
                let color: [UInt8] = t <= 12.2 ? [brighter(130), brighter(96), brighter(80), 255] :
                    d <= 12.2 ? [130, 96, 80, 255] : [0, 0, 0, 0]
                pairedGrid.append(contentsOf: color)
            }
        }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let grid = RetouchSampler.Grid(rgba: pairedGrid, width: w, height: h, region: bounds)
        let target = CGPoint(x: 40.5, y: 50.5)
        guard let enabled = try RetouchSampler.chooseMatch(grid: grid, bounds: bounds, target: target, radius: 8),
              let disabled = try RetouchSampler.chooseMatch(grid: grid, bounds: bounds, target: target, radius: 8,
                                                            matchLighting: false) else {
            throw Failure(detail: "controlled lighting donor not found")
        }
        try require(enabled.point == disabled.point && disabled.lightGain == 1 && enabled.lightGain > 1.05 &&
                    enabled.lightGain <= 1.18, "optional tone matching changed donor or did not match light")
        var highlights = pairedGrid
        let hotPixels: [(Int, UInt8)] = [(65, 248), (67, 252)]
        for (x, level) in hotPixels {
            let i = (50*w+x)*4
            highlights[i] = level; highlights[i+1] = level; highlights[i+2] = level
        }
        let hotGrid = RetouchSampler.Grid(rgba: highlights, width: w, height: h, region: bounds)
        guard let hot = try RetouchSampler.chooseMatch(grid: hotGrid, bounds: bounds, target: target, radius: 8) else {
            throw Failure(detail: "isolated highlight donor unexpectedly refused")
        }
        try require(hot.point == enabled.point && hot.lightGain == 1,
                    "sparse sampler missed donor highlight headroom")


        func lightImage(defect: Bool) throws -> CGImage {
            var rgba = [UInt8]()
            for y in 0..<101 {
                for x in 0..<128 {
                    let t = (x/2+y/2).isMultiple(of: 2) ? 10 : -10
                    let rgb = [130+t, 96+t, 80+t]
                    let lit = rgb.map { x >= 32 ? brighter($0) : UInt8($0) }
                    if defect && abs(x-40) <= 1 && abs(y-50) <= 1 {
                        rgba.append(contentsOf: [248, 15, 225, 255])
                    } else {
                        rgba.append(contentsOf: lit)
                        rgba.append(255)
                    }
                }
            }
            return try makeImage(rgba, width: 128, height: 101)
        }
        let source = try lightImage(defect: true)
        let truth = try renderer.render(lightImage(defect: false), edit: PhotoEdit())
        guard let raw = RetouchSpot(donor: center(20, 50), target: center(40, 50), radius: 0.06, softness: 0.35),
              let matched = RetouchSpot(donor: raw.donor, target: raw.target, radius: raw.radius,
                                        softness: raw.softness, lightGain: gain)
        else { throw Failure(detail: "light fixture spots") }
        let before = try renderer.render(source, edit: PhotoEdit(), retouches: [raw])
        let after = try renderer.render(source, edit: PhotoEdit(), retouches: [matched])
        func centerError(_ image: CGImage) -> Int {
            var sum = 0
            for y in 49...51 {
                for x in 39...41 {
                    sum += zip(pixel(image, x, y).prefix(3), pixel(truth, x, y).prefix(3))
                        .map { abs(Int($0.0)-Int($0.1)) }.reduce(0,+)
                }
            }
            return sum
        }
        let rawError = centerError(before), corrected = centerError(after)
        try require(rawError > 30 && corrected * 2 < rawError, "light match did not improve local mixed-exposure patch")
        try require(try Self.alphaDelta(before, after) == 0, "light match altered alpha")
        let outsideBefore = pixel(before, 74, 50), outsideAfter = pixel(after, 74, 50)
        try require(outsideBefore == outsideAfter, "light match touched outside patch")
        return "LIGHT_MATCH_V1: center error \(rawError)→\(corrected), bounded gain \(gain), equal alpha, unchanged outside, same donor with toggle."
    }

    /// The same edit evaluated on the preview proxy and the larger export.
    /// The witness is location/color parity, not a byte-equality claim between
    /// resolutions. Only a synthetic two-color source is decoded.
    private static func qualifyScale(renderer: PhotoRenderer, folder: URL) throws -> String {
        let bounds = CGRect(x: 0, y: 0, width: 1800, height: 900)
        let red = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 900, height: 900))
        guard let cg = context.createCGImage(red.composited(over: CIImage(color: .blue)), from: bounds,
                                            format: .RGBA8, colorSpace: colorSpace) else {
            throw Failure(detail: "large synthetic fixture")
        }
        let url = folder.appendingPathComponent("large-source.png")
        try renderer.writePNG(cg, to: url)
        let proxy = try renderer.load(url, maxPixelSize: 1600)
        let full = try renderer.load(url, maxPixelSize: 4096)
        try require(renderer.uprightDimensions(url) == CGSize(width: 1800, height: 900) &&
                    proxy.width == 1600 && proxy.height == 800 && full.width == 1800 && full.height == 900,
                    "large input resolution contract")
        guard let spot = RetouchSpot(donor: CGPoint(x: 0.25, y: 0.5), target: CGPoint(x: 0.75, y: 0.5),
                                     radius: 0.03, softness: 0.5) else { throw Failure(detail: "large spot") }
        for image in [proxy, full] {
            let result = try renderer.render(image, edit: PhotoEdit(), retouches: [spot])
            let target = pixel(result, result.width*3/4, result.height/2)
            let outside = pixel(result, result.width*9/10, result.height/2)
            try require(target[0] > 230 && target[2] < 20 && outside[2] > 230 && outside[0] < 20,
                        "normalized spot moved between proxy and export")
        }
        return "RETOUCH_SCALE_V1: 1600×800 preview and 1800×900 export-resolution render target/outside color witnesses matched."
    }

    /// Debug-only observation of the current app process (not device-wide
    /// free memory or an isolated Core Image allocation). The two fields
    /// are reported in bytes by XNU MACH_TASK_BASIC_INFO.
    private static func processRSS() -> (resident: UInt64, peak: UInt64)? {
        var info = mach_task_basic_info_data_t()
        let expectedCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.stride /
                                                     MemoryLayout<natural_t>.stride)
        var count = expectedCount
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(expectedCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= expectedCount else { return nil }
        return (UInt64(info.resident_size), UInt64(info.resident_size_max))
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let c = duration.components
        return Int((Double(c.seconds) * 1000 + Double(c.attoseconds) / 1e15).rounded())
    }

    /// Full-size synthetic source: a 1px stripe can be attenuated by a
    /// 1600px proxy. Verify it directly at export pixels before Auto commits.
    /// No requirement that Auto guesses: a clean manual donor is the fallback.
    private static func qualifyDetail(renderer: PhotoRenderer, folder: URL) throws -> String {
        let w = 4032, h = 3024
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        let skin = CIImage(color: CIColor(red: 0.65, green: 0.46, blue: 0.39, alpha: 1))
        func topRect(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> CGRect {
            CGRect(x: x, y: h-y-height, width: width, height: height)
        }
        var image = CIImage(color: CIColor(red: 1, green: 0, blue: 1, alpha: 1))
            .cropped(to: topRect(2013, 1509, 8, 8)).composited(over: skin)
        let stripes = [2082, 2085]
        for x in stripes {
            image = CIImage(color: .black).cropped(to: topRect(x, 1508, 1, 12)).composited(over: image)
        }
        let input = folder.appendingPathComponent("detail-source.png")
        let output = folder.appendingPathComponent("detail-result.png")
        // Discard the temporary generated full-resolution CGImage immediately
        // after encoding; the native witness loads its actual upright PNG.
        try autoreleasepool {
            guard let cg = context.createCGImage(image, from: bounds, format: .RGBA8, colorSpace: colorSpace) else {
                throw Failure(detail: "4032px fixture creation failed")
            }
            try renderer.writePNG(cg, to: input)
        }
        let original = try Data(contentsOf: input)
        let clock = ContinuousClock()
        let baseline = processRSS()
        let decodeStart = clock.now
        let full = try renderer.load(input, maxPixelSize: 4096)
        let decodeMs = milliseconds(decodeStart.duration(to: clock.now))
        let afterDecode = processRSS()
        try require(full.width == w && full.height == h, "detail fixture unexpectedly resized")
        let radius: Double = 0.008
        let pixels = radius * Double(h)
        let reference = pixel(full, 1940, 1512)
        let dirty = CGPoint(x: 2070.5, y: 1512.5)
        let clean = CGPoint(x: 1940.5, y: 1512.5)
        try require(!(try RetouchSampler.qualifiesDisk(image: full, center: dirty,
                                                        radius: CGFloat(pixels), referenceRGB: reference)),
                    "full-resolution stripe was not rejected")
        try require(try RetouchSampler.qualifiesDisk(image: full, center: clean,
                                                     radius: CGFloat(pixels), referenceRGB: reference),
                    "clean detail disk was refused")
        let target = CGPoint(x: 2016.5 / Double(w), y: 1512.5 / Double(h))
        let autoStart = clock.now
        let automatic = try RetouchSampler.suggest(image: full, target: target, radius: radius, softness: 0.45,
                                                    originalPixels: CGSize(width: w, height: h))
        let autoMs = milliseconds(autoStart.duration(to: clock.now))
        let afterAuto = processRSS()
        guard let manual = RetouchSpot(donor: CGPoint(x: clean.x / CGFloat(w), y: clean.y / CGFloat(h)),
                                       target: target, radius: radius, softness: 0.45) else {
            throw Failure(detail: "clean manual donor")
        }
        // Independent positive control on the same full-resolution source.
        let manualPixel = try autoreleasepool {
            let control = try renderer.render(full, edit: PhotoEdit(), retouches: [manual])
            return pixel(control, 2016, 1512)
        }
        try require(zip(manualPixel, reference).allSatisfy { abs(Int($0.0)-Int($0.1)) <= 2 },
                    "known clean manual donor did not repair detail fixture")
        let chosen = automatic ?? manual
        if let automatic {
            let donor = CGPoint(x: automatic.donor.x * CGFloat(w), y: automatic.donor.y * CGFloat(h))
            try require(try RetouchSampler.qualifiesDisk(image: full, center: donor,
                                                         radius: CGFloat(pixels), referenceRGB: reference),
                        "automatic donor included fine stripe")
        }
        let exportStart = clock.now
        try autoreleasepool {
            let result = try renderer.render(full, edit: PhotoEdit(), retouches: [chosen])
            try renderer.writePNG(result, to: output)
        }
        let exportMs = milliseconds(exportStart.duration(to: clock.now))
        let afterExport = processRSS()
        let resultDecodeStart = clock.now
        let decoded = try renderer.load(output, maxPixelSize: 4096)
        let resultDecodeMs = milliseconds(resultDecodeStart.duration(to: clock.now))
        let repaired = pixel(decoded, 2016, 1512)
        let shiftedStripe = pixel(decoded, 2028, 1512)
        try require(decoded.width == w && decoded.height == h &&
                    zip(repaired, manualPixel).allSatisfy { abs(Int($0.0)-Int($0.1)) <= 2 } &&
                    zip(shiftedStripe, reference).allSatisfy { abs(Int($0.0)-Int($0.1)) <= 2 },
                    "decoded large PNG did not preserve clean patch")
        let sourceUnchanged = try Data(contentsOf: input) == original
        try require(pixel(decoded, stripes[0], 1512) == pixel(full, stripes[0], 1512) &&
                    sourceUnchanged, "detail repair changed outside stripe or original")
        let afterDecodeResult = processRSS()
        func memory(_ measurement: (resident: UInt64, peak: UInt64)?) -> String {
            guard let measurement else { return "unavailable" }
            return "\(measurement.resident)/\(measurement.peak)"
        }
        // Timings surround operations already required by the pixel tests;
        // no duplicate large-image render or performance-dependent pass bar.
        let performance = "RETOUCH_PERF_V1: sourcePNGBytes=\(original.count), decodedRasterBytes=\(full.bytesPerRow * full.height), decodeSourceMs=\(decodeMs), autoSamplerMs=\(autoMs), renderEncodeWarmMs=\(exportMs), decodeResultMs=\(resultDecodeMs), processResident/LifetimePeakBytes baselineAfterFixture=\(memory(baseline)), decoded=\(memory(afterDecode)), auto=\(memory(afterAuto)), exported=\(memory(afterExport)), verified=\(memory(afterDecodeResult))."
        return "RETOUCH_DETAIL_V1: 4032×3024 PNG, thin two-phase donor stripe rejected, \(automatic == nil ? "manual fallback" : "Auto clean donor") verified, clean target/outside stripe retained. | \(performance)"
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
        // A declared earlier spot is still a defect in the pristine donor
        // source. A single isolated pixel can be intentionally tolerated by
        // the disk quality gate, but a known target must never be resampled.
        var nearby = [UInt8]()
        for y in 0..<101 {
            for x in 0..<128 {
                if (abs(x-40) <= 1 && abs(y-50) <= 1) || (x == 49 && y == 48) {
                    nearby.append(contentsOf: [248, 15, 225, 255])
                } else {
                    nearby.append(contentsOf: [162, 116, 99, 255])
                }
            }
        }
        let nearBounds = CGRect(x: 0, y: 0, width: 128, height: 101)
        let nearGrid = RetouchSampler.Grid(rgba: nearby, width: 128, height: 101, region: nearBounds)
        let current = CGPoint(x: 40.5, y: 50.5)
        let earlier = RetouchSampler.Disk(center: CGPoint(x: 49.5, y: 48.5), radius: 6.06)
        guard let unguarded = try RetouchSampler.chooseMatch(grid: nearGrid, bounds: nearBounds,
                                                            target: current, radius: 6.06) else {
            throw Failure(detail: "nearby defect counterexample lost")
        }
        try require(hypot(unguarded.point.x-earlier.center.x, unguarded.point.y-earlier.center.y) < 12.12,
                    "nearby defect negative control did not overlap")
        if let guarded = try RetouchSampler.chooseMatch(grid: nearGrid, bounds: nearBounds,
                                                        target: current, radius: 6.06, avoiding: [earlier]) {
            try require(hypot(guarded.point.x-earlier.center.x, guarded.point.y-earlier.center.y) >= 12.12,
                        "Auto copied an already-declared nearby defect")
        }
        // 47 saved spots + eight queued targets is the maximum exclusion
        // set even though only one of those targets can fit in the recipe.
        let distant = RetouchSampler.Disk(center: CGPoint(x: 120.5, y: 95.5), radius: 1)
        let maximum = RetouchSpot.limit + RetouchStroke.maximum - 1
        let fullSet = Array(repeating: distant, count: maximum)
        let admitted = try RetouchSampler.chooseMatch(grid: nearGrid, bounds: nearBounds,
                                                       target: current, radius: 6.06, avoiding: fullSet)
        try require(admitted?.point == unguarded.point, "55 exclusions incorrectly refused a clean donor")
        let blocked = Array(fullSet.dropLast()) + [earlier]
        if let guarded = try RetouchSampler.chooseMatch(grid: nearGrid, bounds: nearBounds,
                                                        target: current, radius: 6.06, avoiding: blocked) {
            try require(hypot(guarded.point.x-earlier.center.x, guarded.point.y-earlier.center.y) >= 12.12,
                        "capacity-skipped target was sampled as donor")
        }
        try require(try RetouchSampler.chooseMatch(grid: nearGrid, bounds: nearBounds,
                                                  target: current, radius: 6.06, avoiding: fullSet + [distant]) == nil,
                    "exclusion bound exceeded")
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

    private static func qualifyStrokeSpacing() throws {
        let size = CGSize(width: 120, height: 80)
        func normalized(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: x / size.width, y: y / size.height)
        }
        let from = normalized(20.5, 30.5), to = normalized(44.5, 30.5)
        var sparse = RetouchStroke()
        sparse.append(from, pixels: size, radius: 0.05)
        sparse.append(to, pixels: size, radius: 0.05)
        var dense = RetouchStroke()
        for x in 20...44 {
            let p = normalized(Double(x)+0.5, 30.5)
            dense.append(p, pixels: size, radius: 0.05)
            dense.append(p, pixels: size, radius: 0.05)
        }
        let expected = Array(stride(from: 20.5, through: 44.5, by: 4.0)).map { normalized($0,30.5) }
        try require(sparse.points == expected && dense.points == expected,
                    "stroke spacing depends on touch event frequency")
        let larger = CGSize(width: 480, height: 320)
        var scaled = RetouchStroke()
        scaled.append(from, pixels: larger, radius: 0.05)
        scaled.append(to, pixels: larger, radius: 0.05)
        try require(scaled.points.count == expected.count &&
                    zip(scaled.points, expected).allSatisfy {
                        abs($0.0.x-$0.1.x)*larger.width <= 1 && abs($0.0.y-$0.1.y)*larger.height <= 1
                    }, "stroke spacing changed with source resolution")
        var bounded = RetouchStroke()
        bounded.append(normalized(0.5, 30.5), pixels: size, radius: 0.025)
        bounded.append(normalized(119.5, 30.5), pixels: size, radius: 0.025)
        try require(bounded.isFull && bounded.points.count == RetouchStroke.maximum, "stroke cap exceeded")
        var separated = RetouchStroke()
        separated.append(from, pixels: size, radius: 0.05)
        separated.breakSegment()
        separated.append(to, pixels: size, radius: 0.05)
        try require(separated.points == [from,to], "stroke bridged uncaptured letterbox")
        var returned = RetouchStroke()
        returned.append(from, pixels: size, radius: 0.05)
        returned.append(to, pixels: size, radius: 0.05)
        returned.append(from, pixels: size, radius: 0.05)
        try require(returned.points == expected, "return drag duplicated known stroke targets")
        // Counterexample: snapping every diagonal input event to pixels
        // creates a staircase whose integrated length depends on frequency.
        let diagonalEnd = normalized(44.5, 37.5)
        var diagonalSparse = RetouchStroke()
        diagonalSparse.append(from, pixels: size, radius: 0.05)
        diagonalSparse.append(diagonalEnd, pixels: size, radius: 0.05)
        var diagonalDense = RetouchStroke()
        for i in 0...100 {
            let t = Double(i)/100
            diagonalDense.append(CGPoint(x: from.x+(diagonalEnd.x-from.x)*t,
                                         y: from.y+(diagonalEnd.y-from.y)*t), pixels: size, radius: 0.05)
        }
        try require(diagonalSparse.points.count == 7 && diagonalDense.points.count == 7 &&
                    zip(diagonalSparse.points, diagonalDense.points).allSatisfy {
                        abs($0.0.x-$0.1.x)*size.width <= 1 && abs($0.0.y-$0.1.y)*size.height <= 1
                    }, "diagonal event density changed source spacing")
        // At 47/48 points, only one more accepted donor fits; skipped
        // targets have not been evaluated and are not uncertain texture.
        let queue = bounded.points
        func candidate(_ target: CGPoint) -> RetouchSpot? {
            RetouchSpot(donor: CGPoint(x: 0.5, y: 0.8), target: target, radius: 0.025, softness: 0.5)
        }
        var calls = 0
        let full = try RetouchBatchOutcome.evaluate(targets: queue, capacity: 1) { target in
            calls += 1
            return candidate(target)
        }
        try require(calls == 1 && full.spots.count == 1 && full.uncertain == 0 &&
                    full.skippedCapacity == 7 && full.remaining == 0 &&
                    full.notice?.contains("7 skipped: 48-spot limit") == true &&
                    full.notice?.contains("Use Sample") == false,
                    "capacity skip mislabeled as uncertain texture")
        calls = 0
        let retry = try RetouchBatchOutcome.evaluate(targets: queue, capacity: 1) { target in
            calls += 1
            return calls == 1 ? nil : candidate(target)
        }
        try require(calls == 2 && retry.spots.first?.target == queue[1] && retry.uncertain == 1 &&
                    retry.skippedCapacity == 6 && retry.notice?.contains("Use Sample") == false,
                    "refused point consumed capacity or suggested impossible Sample")
        calls = 0
        let partial = try RetouchBatchOutcome.evaluate(targets: queue, capacity: 8) { target in
            calls += 1
            return calls == 1 ? nil : candidate(target)
        }
        try require(calls == 8 && partial.spots.count == 7 && partial.uncertain == 1 &&
                    partial.skippedCapacity == 0 && partial.remaining == 1 &&
                    partial.notice?.contains("Use Sample") == true,
                    "actual uncertain texture did not offer manual Sample")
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
