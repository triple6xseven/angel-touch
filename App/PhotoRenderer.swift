// SPDX-License-Identifier: MIT
import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// CIContext supports concurrent renders. Filters and graphs are local to
/// each request so a cancelled preview and a fresh export share no edit state.
final class PhotoRenderer: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private enum Failure: LocalizedError {
        case decode, render, mask, save

        var errorDescription: String? {
            switch self {
            case .decode: return "Couldn’t open this photo. Try a local JPEG, HEIC or PNG."
            case .render: return "Couldn’t render the photo on this device."
            case .mask: return "The subject mask is empty. Select a subject again."
            case .save: return "Couldn’t write a new PNG. Check available storage and try again."
            }
        }
    }

    /// Ask Image I/O for a bounded, upright decode directly from the original.
    func load(_ url: URL, maxPixelSize: Int = 1280) throws -> CGImage {
        try Task.checkCancellation()
        let limit = min(4096, maxPixelSize)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard url.isFileURL, limit > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                               options as CFDictionary),
              max(image.width, image.height) <= limit else { throw Failure.decode }
        try Task.checkCancellation()
        return image
    }

    /// Full upright source dimensions from Image I/O metadata, without
    /// decoding a full-size bitmap solely to snap a retouch coordinate.
    func uprightDimensions(_ url: URL) -> CGSize? {
        guard url.isFileURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(
                  source, CGImageSourceGetPrimaryImageIndex(source), nil
              ) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let h = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              w.doubleValue.isFinite, h.doubleValue.isFinite,
              w.doubleValue >= 1, h.doubleValue >= 1 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let rotated = (5...8).contains(orientation)
        return CGSize(width: rotated ? h.doubleValue : w.doubleValue,
                      height: rotated ? w.doubleValue : h.doubleValue)
    }

    /// Scale the soft Vision matte before any manual corrections. A larger
    /// source can guide the interpolation with its own luminance edges. Keep
    /// the work in the lazy Core Image graph until rendering or brush painting.
    func alignedMask(_ mask: CIImage, to image: CGImage) throws -> CIImage {
        try Task.checkCancellation()
        let bounds = mask.extent
        let target = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull,
              bounds.width.isFinite, bounds.height.isFinite,
              max(image.width, image.height) <= 4096 else { throw Failure.mask }
        if bounds == target { return mask }
        let upright = mask.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
        if bounds.width < target.width, bounds.height < target.height {
            let filter = CIFilter.edgePreserveUpsample()
            filter.inputImage = CIImage(cgImage: image)
            filter.smallImage = upright
            filter.spatialSigma = 1.5
            filter.lumaSigma = 0.1
            if let guided = filter.outputImage, guided.extent == target { return guided }
        }
        return upright.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: target.width / bounds.width,
                                               y: target.height / bounds.height))
            .cropped(to: target)
    }

    /// The optional grayscale mask belongs to the upright, uncropped original.
    /// Reproject it before applying the same orientation and crop to both layers.
    func render(_ image: CGImage, edit: PhotoEdit, mask: CIImage? = nil,
                backgroundImage: CGImage? = nil, retouches: [RetouchSpot] = [],
                markup: [MarkupStroke] = []) throws -> CGImage {
        try Task.checkCancellation()
        var recipe = edit.normalized
        guard max(image.width, image.height) <= 4096,
              let rect = recipe.cropRect(width: image.width, height: image.height) else { throw Failure.render }
        if let backgroundImage {
            guard max(backgroundImage.width, backgroundImage.height) <= 4096 else { throw Failure.render }
            recipe.backdrop = .clear
        }
        let source = try RetouchRenderer.apply(retouches, to: CIImage(cgImage: image))
        let original = framed(source, edit: recipe, rect: rect)
        var result = try graded(original, edit: recipe)
        if let mask {
            let scaled = try alignedMask(mask, to: image)
            let matte = framed(scaled, edit: recipe, rect: rect)
            result = composite(result, mask: matte, original: original, edit: recipe)
        }
        // Fit the replacement to the final frame, independently of the
        // subject's rotation, filters and crop. Source-over also respects
        // transparent pixels already present in an imported PNG.
        if let backgroundImage {
            let photo = CIImage(cgImage: backgroundImage)
            let frame = original.extent
            let scale = max(frame.width / photo.extent.width, frame.height / photo.extent.height)
            let fill = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                         tx: frame.midX - photo.extent.midX * scale,
                                         ty: frame.midY - photo.extent.midY * scale)
            let underlay = photo.clampedToExtent()
                .transformed(by: fill, highQualityDownsample: true)
                .cropped(to: frame)
            result = result.composited(over: underlay)
        }
        let renderedPhoto = try rasterize(result, in: original.extent)
        guard !markup.isEmpty else { return renderedPhoto }
        guard let geometry = PhotoMarkupGeometry(edit: recipe, width: image.width, height: image.height) else {
            throw Failure.render
        }
        return try MarkupPainter.renderStudio(renderedPhoto, strokes: markup, geometry: geometry)
    }

    /// Render small display-only layers from exactly the selected mask and
    /// the same orientation/crop used by the independent photo render.
    func maskReveal(_ mask: CIImage, image: CGImage, edit: PhotoEdit) throws -> MaskRevealFrame {
        try Task.checkCancellation()
        let recipe = edit.normalized
        guard let rect = recipe.cropRect(width: image.width, height: image.height) else { throw Failure.mask }
        let matte = framed(try alignedMask(mask, to: image), edit: recipe, rect: rect)
        let layers = try MaskReveal.layers(matte)
        return try MaskRevealFrame(fill: rasterize(layers.fill, in: layers.fill.extent),
                                   contour: rasterize(layers.contour, in: layers.contour.extent))
    }

    /// Render each swatch from the same small, centered square of the photo.
    func thumbnails(_ image: CGImage, size: Int = 128) throws -> [PhotoLook: CGImage] {
        try Task.checkCancellation()
        let side = min(image.width, image.height)
        let target = min(256, min(side, size))
        guard target > 0 else { throw Failure.render }
        var square = PhotoEdit()
        square.crop = .square
        guard let rect = square.cropRect(width: image.width, height: image.height) else { throw Failure.render }
        let crop = framed(CIImage(cgImage: image), edit: square, rect: rect)
        let scaled = crop.clampedToExtent().applyingFilter("CILanczosScaleTransform", parameters: [
            kCIInputScaleKey: Double(target) / Double(side), kCIInputAspectRatioKey: 1
        ])
        let bounds = CGRect(x: 0, y: 0, width: target, height: target)
        let base = try rasterize(scaled, in: bounds)
        let sample = CIImage(cgImage: base)
        var previews: [PhotoLook: CGImage] = [.original: base]
        for look in PhotoLook.allCases where look != .original {
            try Task.checkCancellation()
            previews[look] = try rasterize(styled(sample, look: look), in: bounds)
        }
        return previews
    }

    /// A new PNG contains the rendered pixels, including transparency. Never
    /// publish a partial file or overwrite an existing original or prior export.
    func writePNG(_ image: CGImage, to url: URL) throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard url.isFileURL, url.pathExtension.lowercased() == "png",
              !fm.fileExists(atPath: url.path) else { throw Failure.save }
        let scratch = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".png")
        defer { try? fm.removeItem(at: scratch) }
        guard let output = CGImageDestinationCreateWithURL(scratch as CFURL, UTType.png.identifier as CFString,
                                                           1, nil) else { throw Failure.save }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw Failure.save }
        try Task.checkCancellation()
        try fm.moveItem(at: scratch, to: url)
    }

    private func rasterize(_ image: CIImage, in rect: CGRect) throws -> CGImage {
        try Task.checkCancellation()
        guard let result = context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: colorSpace)
        else { throw Failure.render }
        try Task.checkCancellation()
        return result
    }

    private func framed(_ image: CIImage, edit: PhotoEdit, rect: PixelRect) -> CIImage {
        let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        var oriented = image.oriented(orientations[edit.quarterTurns])
        if edit.mirrored { oriented = oriented.oriented(.upMirrored) }
        // Core Image has a bottom-left origin. EditingCore measures from top left.
        let x = oriented.extent.minX + CGFloat(rect.x)
        let y = oriented.extent.maxY - CGFloat(rect.y + rect.height)
        let frame = CGRect(x: x, y: y, width: CGFloat(rect.width), height: CGFloat(rect.height))
        return oriented.cropped(to: frame).transformed(by: CGAffineTransform(translationX: -x, y: -y))
    }

    private func graded(_ image: CIImage, edit: PhotoEdit) throws -> CIImage {
        var result = image
        if edit.exposure != 0 {
            result = result.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: edit.exposure])
        }
        if edit.contrast != 0 || edit.saturation != 0 {
            result = result.applyingFilter("CIColorControls", parameters: [
                kCIInputContrastKey: 1 + 0.45 * edit.contrast,
                kCIInputSaturationKey: 1 + edit.saturation
            ])
        }
        if edit.warmth != 0 { result = tint(result, warmth: CGFloat(edit.warmth)) }
        if edit.look != .original, edit.intensity > 0 {
            let effect = try styled(result, look: edit.look)
            result = edit.intensity == 1 ? effect : result.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: effect, kCIInputTimeKey: edit.intensity
            ])
        }
        if edit.vignette > 0 {
            let area = image.extent
            result = result.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: area.midX, y: area.midY),
                kCIInputRadiusKey: min(area.width, area.height) * 0.42,
                kCIInputIntensityKey: 1.6 * edit.vignette
            ])
        }
        return result.cropped(to: image.extent)
    }

    private func tint(_ image: CIImage, warmth: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 1 + 0.30 * warmth, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 1 - 0.35 * warmth, w: 0)
        ])
    }

    private func styled(_ image: CIImage, look: PhotoLook) throws -> CIImage {
        let short = min(image.extent.width, image.extent.height)
        switch look {
        case .original: return image
        case .film:
            return image.applyingFilter("CIPhotoEffectTransfer")
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.82])
        case .chrome: return image.applyingFilter("CIPhotoEffectChrome")
        case .amber:
            return tint(image, warmth: 0.85)
                .applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: 0.28])
        case .arctic:
            return tint(image, warmth: -0.95)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.72])
        case .noir: return image.applyingFilter("CIPhotoEffectNoir")
        case .fade: return image.applyingFilter("CIPhotoEffectFade")
        case .punch:
            return image.applyingFilter("CIVibrance", parameters: ["inputAmount": 0.82])
                .applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.12])
        case .bloom:
            return image.clampedToExtent().applyingFilter("CIBloom", parameters: [
                kCIInputRadiusKey: max(1, short * 0.013), kCIInputIntensityKey: 0.72
            ]).cropped(to: image.extent)
        case .comic: return image.applyingFilter("CIComicEffect").cropped(to: image.extent)
        case .pineMist, .silverRain, .blueHour, .amberDusk, .moonshade, .cedarHaze:
            guard let cinematic = look.cinematic else { throw Failure.render }
            // Core Image's default working space is extended linear sRGB.
            // Reuse the same affine SDR graph as the video renderer rather
            // than applying an unrelated second photo-only approximation.
            return try GradeFilter.apply(image, grade: cinematic.grade)
        }
    }

    private func composite(_ foreground: CIImage, mask: CIImage, original: CIImage, edit: PhotoEdit) -> CIImage {
        let area = original.extent
        let short = min(area.width, area.height)
        func solid(_ color: CIColor) -> CIImage { CIImage(color: color).cropped(to: area) }
        func blend(_ subject: CIImage, over base: CIImage, through matte: CIImage) -> CIImage {
            subject.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: matte
            ]).cropped(to: area)
        }
        func expand(_ matte: CIImage, by radius: CGFloat) -> CIImage {
            matte.clampedToExtent().applyingFilter(radius > 0 ? "CIMorphologyMaximum" : "CIMorphologyMinimum",
                parameters: [kCIInputRadiusKey: max(1, abs(radius))]).cropped(to: area)
        }
        var background: CIImage
        switch edit.backdrop {
        case .clear: background = solid(.clear)
        case .blur:
            // Match perceived blur on the preview proxy and full-resolution
            // PNG. At zero bypass the GPU filter entirely.
            let radius = short * 0.048 * CGFloat(edit.backdropBlur)
            background = radius == 0 ? original : original.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: area)
        case .white: background = solid(.white)
        case .charcoal: background = solid(CIColor(red: 0.10, green: 0.11, blue: 0.15))
        case .sky: background = solid(CIColor(red: 0.54, green: 0.79, blue: 1))
        case .peach: background = solid(CIColor(red: 1, green: 0.74, blue: 0.62))
        }
        // Proportional radii preserve the visual width between preview and PNG.
        let matte = edit.edge == 0 ? mask : expand(mask, by: CGFloat(edit.edge) * short * 0.005)
        if edit.outline > 0 {
            let border = expand(matte, by: CGFloat(edit.outline) * short * 0.012)
            background = blend(solid(.white), over: background, through: border)
        }
        return blend(foreground, over: background, through: matte)
    }
}

#if DEBUG
extension PhotoRenderer {
    /// Exercise the real pixel pipeline with a deterministic mask. Vision
    /// detection itself still requires a supported device and representative photos.
    static func smokeTest() throws -> String {
        let renderer = PhotoRenderer()
        func rgba(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            let pixel = CGRect(x: x, y: image.height - 1 - y, width: 1, height: 1)
            bytes.withUnsafeMutableBytes { raw in
                if let address = raw.baseAddress {
                    renderer.context.render(CIImage(cgImage: image), toBitmap: address,
                                            rowBytes: 4, bounds: pixel, format: .RGBA8,
                                            colorSpace: renderer.colorSpace)
                }
            }
            return bytes
        }

        // A red upper-left quadrant on blue. Mask the same quadrant at half scale.
        let full = CGRect(x: 0, y: 0, width: 300, height: 200)
        let red = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 100, width: 150, height: 100))
        let source = try renderer.rasterize(red.composited(over: CIImage(color: .blue)), in: full)
        let mask = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 50, width: 75, height: 50))
            .composited(over: CIImage(color: .black)).cropped(to: CGRect(x: 0, y: 0, width: 150, height: 100))
        var edit = PhotoEdit()
        edit.quarterTurns = 1
        edit.mirrored = true
        edit.crop = .square
        edit.look = .noir
        edit.intensity = 0
        let clear = try renderer.render(source, edit: edit, mask: mask)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        try renderer.writePNG(clear, to: file)
        let decoded = try renderer.load(file)
        let subject = rgba(decoded, 40, 40)
        guard decoded.width == 200, decoded.height == 200,
              subject[0] > 230, subject[2] < 20, subject[3] > 250,
              rgba(decoded, 160, 40)[3] < 5, rgba(decoded, 40, 160)[3] < 5 else { throw Failure.mask }
        do {
            try renderer.writePNG(clear, to: file)
            throw Failure.render
        } catch Failure.save {}

        edit.intensity = 1
        edit.backdrop = .white
        edit.outline = 1
        edit.edge = -1
        let opaque = try renderer.render(source, edit: edit, mask: mask)
        let mono = rgba(opaque, 40, 40)
        guard abs(Int(mono[0]) - Int(mono[2])) < 20, mono[3] > 250,
              rgba(opaque, 160, 40).allSatisfy({ $0 > 245 }) else { throw Failure.render }

        // The middle 100 columns of a 400 × 100 panorama should cover the
        // square. A stretched, off-center or rotated photo gives other colors.
        let left = CIImage(color: .green).cropped(to: CGRect(x: 150, y: 0, width: 50, height: 100))
        let right = CIImage(color: .blue).cropped(to: CGRect(x: 200, y: 0, width: 50, height: 100))
        let panorama = try renderer.rasterize(left.composited(over: right).composited(over: CIImage(color: .black)),
                                              in: CGRect(x: 0, y: 0, width: 400, height: 100))
        let replaced = try renderer.render(source, edit: edit, mask: mask, backgroundImage: panorama)
        let green = rgba(replaced, 40, 160), blue = rgba(replaced, 160, 40)
        let retained = rgba(replaced, 40, 40)
        guard replaced.width == 200, replaced.height == 200,
              mono.indices.allSatisfy({ abs(Int(retained[$0]) - Int(mono[$0])) < 5 }),
              green[1] > 230, green[0] < 20, green[2] < 20, green[3] > 250,
              blue[2] > 230, blue[0] < 20, blue[1] < 20, blue[3] > 250 else { throw Failure.render }
        // Independent source colors + actual PNG: crop starts in red and
        // ends in blue. Neither resizing nor rotating may resample the old edit.
        var free = PhotoEdit()
        free.adjustCrop(.topLeft, dx: 0.25, dy: 0.25, width: 300, height: 200)
        let freeImage = try renderer.render(source, edit: free)
        let freeFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: freeFile) }
        try renderer.writePNG(freeImage, to: freeFile)
        let decodedFree = try renderer.load(freeFile)
        guard decodedFree.width == 225, decodedFree.height == 150,
              rgba(decodedFree, 10, 10)[0] > 230, rgba(decodedFree, 210, 135)[2] > 230,
              freeImage.width == 225, freeImage.height == 150,
              rgba(freeImage, 10, 10)[0] > 230,
              rgba(freeImage, 210, 135)[2] > 230 else { throw Failure.render }
        free.rotateCropClockwise()
        free.flipCropHorizontally()
        let turned = try renderer.render(source, edit: free)
        guard turned.width == 150, turned.height == 225,
              rgba(turned, 10, 10)[0] > 230,
              rgba(turned, 135, 210)[2] > 230 else { throw Failure.render }
        let previews = try renderer.thumbnails(source, size: 64)
        guard previews.count == PhotoLook.allCases.count,
              previews.values.allSatisfy({ $0.width == 64 && $0.height == 64 }) else { throw Failure.render }
        // Original cinematic recipes: actual native image graph, not UI
        // swatch labels. Compare neutral, full and decoded PNG, plus alpha.
        let lookBounds = CGRect(x: 0, y: 0, width: 120, height: 24)
        let swatches: [CIColor] = [
            CIColor(red: 0.15, green: 0.15, blue: 0.15),
            CIColor(red: 0.46, green: 0.46, blue: 0.46),
            CIColor(red: 0.86, green: 0.86, blue: 0.86),
            CIColor(red: 0.7, green: 0.48, blue: 0.34),
            CIColor(red: 0.24, green: 0.64, blue: 0.35),
            CIColor(red: 0.35, green: 0.46, blue: 0.75)
        ]
        var strip = CIImage(color: .clear).cropped(to: lookBounds)
        for (i, color) in swatches.enumerated() {
            strip = CIImage(color: color).cropped(to: CGRect(x: i * 20, y: 0, width: 20, height: 24))
                .composited(over: strip)
        }
        let lookSource = try renderer.rasterize(strip, in: lookBounds)
        let baseline = try renderer.render(lookSource, edit: PhotoEdit())
        let points = (0..<6).map { $0 * 20 + 10 }
        func signature(_ image: CGImage) -> [UInt8] { points.flatMap { rgba(image, $0, 12) } }
        let baselineSignature = signature(baseline)
        var signatures: [[UInt8]] = []
        for look in PhotoLook.allCases where look.cinematic != nil {
            var recipe = PhotoEdit(); recipe.look = look; recipe.intensity = 0
            let unchanged = try renderer.render(lookSource, edit: recipe)
            guard signature(unchanged) == baselineSignature else { throw Failure.render }
            recipe.intensity = 1
            let fullLook = try renderer.render(lookSource, edit: recipe)
            let sig = signature(fullLook)
            guard fullLook.width == 120, fullLook.height == 24, sig != baselineSignature,
                  sig.indices.filter({ $0 % 4 == 3 }).allSatisfy({ sig[$0] == 255 })
            else { throw Failure.render }
            let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            defer { try? FileManager.default.removeItem(at: target) }
            try renderer.writePNG(fullLook, to: target)
            let decodedLook = try renderer.load(target)
            guard zip(signature(decodedLook), sig).allSatisfy({ abs(Int($0.0) - Int($0.1)) <= 1 }) else {
                throw Failure.render
            }
            signatures.append(sig)
        }
        guard signatures.count == CinematicLook.allCases.count else { throw Failure.render }
        for i in signatures.indices {
            for j in signatures.indices where j > i {
                let difference = zip(signatures[i], signatures[j]).map { abs(Int($0.0) - Int($0.1)) }.max() ?? 0
                guard difference >= 7 else { throw Failure.render }
            }
        }
        let cinematicProof = "CINEMATIC_LOOKS_V1: six distinct native PNG grade recipes, exact zero strength, preserved dimensions and alpha."
        // A controlled high-frequency backdrop and independently known flat
        // subject. Both actual strength extremes must change ONLY the
        // intended background, and decoded PNG must preserve the result.
        let blurArea = CGRect(x: 0, y: 0, width: 240, height: 160)
        var striped = CIImage(color: .black).cropped(to: blurArea)
        for x in stride(from: 80, to: 240, by: 8) {
            striped = CIImage(color: .white).cropped(to: CGRect(x:x,y:0,width:4,height:160))
                .composited(over: striped)
        }
        let subjectRect = CGRect(x: 0, y: 0, width: 80, height: 160)
        striped = CIImage(color: .red).cropped(to: subjectRect).composited(over: striped)
        let blurSource = try renderer.rasterize(striped,in:blurArea)
        let blurMask = CIImage(color: .white).cropped(to: subjectRect)
            .composited(over: CIImage(color: .black)).cropped(to: blurArea)
        var blurEdit = PhotoEdit(); blurEdit.backdrop = .blur; blurEdit.backdropBlur = 0
        let sharp = try renderer.render(blurSource,edit:blurEdit,mask:blurMask)
        blurEdit.backdropBlur = 0.5
        let medium = try renderer.render(blurSource,edit:blurEdit,mask:blurMask)
        blurEdit.backdropBlur = 1
        let strong = try renderer.render(blurSource,edit:blurEdit,mask:blurMask)
        func contrast(_ frame: CGImage) -> Int {
            stride(from: 146, to: 202, by: 8).reduce(0) { total,x in
                total + abs(Int(rgba(frame,x,80)[0])-Int(rgba(frame,x+4,80)[0]))
            }
        }
        let sharpContrast=contrast(sharp), mediumContrast=contrast(medium), strongContrast=contrast(strong)
        guard sharpContrast > 1200, mediumContrast < sharpContrast / 2,
              strongContrast <= mediumContrast + 14, strongContrast < sharpContrast / 4,
              rgba(sharp,30,80)==rgba(medium,30,80), rgba(medium,30,80)==rgba(strong,30,80)
        else { throw Failure.render }
        let blurFile=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".png")
        defer { try? FileManager.default.removeItem(at:blurFile) }
        try renderer.writePNG(strong,to:blurFile)
        let reopenedBlur=try renderer.load(blurFile)
        guard abs(contrast(reopenedBlur)-strongContrast)<=14, rgba(reopenedBlur,30,80)==rgba(strong,30,80)
        else { throw Failure.render }
        let blurProof = "BACKGROUND_BLUR_V1: actual 0/50/100% contrast \(sharpContrast)/\(mediumContrast)/\(strongContrast), foreground and PNG unchanged."
        let retouch = try RetouchQualification.run(renderer: renderer)
        let reveal = try RetouchQualification.reveal(renderer: renderer)
        return "Photo studio: rotated and mirrored mask, 200×200 PNG alpha, overwrite protection, Noir, white and center-cropped photo backgrounds free-corner PNG geometry/orientation and \(previews.count) thumbnails verified. | \(retouch) | \(reveal) | \(blurProof) | \(cinematicProof)"
    }
}
#endif
