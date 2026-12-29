// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Local foreground extraction. The only production matte comes from one
/// real Vision foreground-instance request on an upright bounded proxy.
/// The photo itself is decoded at its exact dimensions into the supported
/// original RGB8 profile; only the coverage mask is interpolated.
enum BatchCutoutRenderer {
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    private static let bandRows = 64
    private struct Raster {
        let geometry: BatchCutoutGeometry
        let space: CGColorSpace
        var bytes: Data // top-left RGBA8 premultiplied, original RGB space
    }

    static let worker: BatchCutoutDiskStore.Renderer = { source, destination, input, options, budget in
        try await render(source: source, destination: destination, input: input, options: options, byteBudget: budget)
    }

    static func render(source: URL, destination: URL, input: BatchCutoutInputReceipt,
                       options: BatchCutoutOptions, byteBudget: Int64) async throws -> BatchCutoutResultReceipt {
        try Task.checkCancellation()
        guard input.isValid, options.isValid, try BatchCutoutImageVerifier.identity(source) == input.file else {
            throw BatchCutoutRenderFailure(.unsupportedSource)
        }
        let mask: CIImage
        do { mask = try await visionMask(source) }
        catch is CancellationError { throw CancellationError() }
        catch { throw BatchCutoutRenderFailure(.invalidMask) }
        try Task.checkCancellation()
        return try renderVerifiedMask(source: source, destination: destination, input: input, options: options,
                                      byteBudget: byteBudget, mask: mask)
    }

    private static func visionMask(_ source: URL) async throws -> CIImage {
        let proxy: CGImage = try autoreleasepool {
            guard let decoder = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(decoder, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary), max(image.width, image.height) <= 1600 else { throw BatchCutoutImageVerifier.Failure.unsupported }
            return image
        }
        let inference = try await MagneticCutout(image: proxy)
        try Task.checkCancellation()
        return try await inference.mask(at: nil as CGPoint?)
    }

    /// Separate mask injection seam is fileprivate; only the DEBUG fixture
    /// may exercise it with an authored matte. Never use a fallback matte in
    /// production if Vision returns no usable result.
    fileprivate static func renderVerifiedMask(source: URL, destination: URL, input: BatchCutoutInputReceipt,
                                               options: BatchCutoutOptions, byteBudget: Int64,
                                               mask: CIImage) throws -> BatchCutoutResultReceipt {
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
        let encoded: (foreground: PixelRect, output: BatchCutoutGeometry, transparent: Int, nonzero: Int) = try autoreleasepool {
            var raster = try loadExactUpright(source, expected: input)
            let foreground = try apply(mask, to: &raster, context: context)
            if options.style == .sticker {
                raster = try padded(raster, foreground: foreground, options: options)
                try outline(&raster, radius: options.radius, context: context)
            }
            let output = raster.geometry
            var transparent = 0
            raster.bytes.withUnsafeBytes { base in
                let b = base.bindMemory(to: UInt8.self)
                for i in Swift.stride(from: 3, to: b.count, by: 4) where b[i] == 0 { transparent += 1 }
            }
            let nonzero = output.width * output.height-transparent
            guard transparent > 0, nonzero > 0 else { throw BatchCutoutRenderFailure(.invalidMask) }
            try Task.checkCancellation()
            guard let provider = CGDataProvider(data: raster.bytes as CFData),
                  let cg = CGImage(width: output.width, height: output.height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: output.width*4, space: raster.space, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw BatchCutoutRenderFailure(.writeFailed) }
            try writeBoundedPNG(cg, destination: destination, budget: byteBudget)
            return (foreground, output, transparent, nonzero)
        }
        // Release source/raster/encoder before independently decoding output.
        try Task.checkCancellation()
        let file = try BatchCutoutImageVerifier.identity(destination)
        let receipt = BatchCutoutResultReceipt(input: input, options: options, file: file,
            output: encoded.output, color: input.color, foreground: encoded.foreground,
            transparentPixels: encoded.transparent, nonzeroAlphaPixels: encoded.nonzero)
        guard receipt.isValid, file.bytes <= byteBudget,
              try BatchCutoutImageVerifier.inspectResult(destination, expected: receipt) else { throw BatchCutoutRenderFailure(.writeFailed) }
        return receipt
    }

    /// Exact integer orientation mapping, using the original full-dimension
    /// decoder and bounded raw strips. No thumbnail-based source raster.
    private static func loadExactUpright(_ url: URL, expected: BatchCutoutInputReceipt) throws -> Raster {
        try autoreleasepool {
            guard let decoder = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(decoder, 0, nil) as? [CFString: Any],
                  let orientation = BatchCutoutEXIFOrientation(rawValue: UInt32(exactly: properties[kCGImagePropertyOrientation] as? Int ?? 1) ?? 0),
                  let raw = CGImageSourceCreateImageAtIndex(decoder, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                  raw.bitsPerComponent == 8, let space = raw.colorSpace,
                  BatchCutoutImageVerifier.color(space) == expected.color,
                  let geometry = BatchCutoutGeometry(width: orientation.swapsAxes ? raw.height : raw.width,
                    height: orientation.swapsAxes ? raw.width : raw.height), geometry == expected.upright else {
                throw BatchCutoutRenderFailure(.unsupportedSource)
            }
            var result = Data(count: geometry.width * geometry.height * 4)
            let stride = raw.width * 4
            var stripBytes = [UInt8](repeating: 0, count: stride * min(bandRows, raw.height))
            try result.withUnsafeMutableBytes { output in
                let target = output.bindMemory(to: UInt8.self)
                for y in Swift.stride(from: 0, to: raw.height, by: bandRows) {
                    try Task.checkCancellation()
                    let h = min(bandRows, raw.height-y)
                    try autoreleasepool {
                        guard let strip = raw.cropping(to: CGRect(x: 0, y: y, width: raw.width, height: h)) else { throw BatchCutoutRenderFailure(.unsupportedSource) }
                        try stripBytes.withUnsafeMutableBytes { band in
                            guard let ctx = CGContext(data: band.baseAddress, width: raw.width, height: h, bitsPerComponent: 8,
                                bytesPerRow: stride, space: space, bitmapInfo: bitmapInfo) else { throw BatchCutoutRenderFailure(.unsupportedSource) }
                            ctx.setBlendMode(.copy); ctx.interpolationQuality = .none
                            ctx.draw(strip, in: CGRect(x: 0, y: 0, width: raw.width, height: h))
                            let source = band.bindMemory(to: UInt8.self)
                            for row in 0..<h { for x in 0..<raw.width {
                                guard let index = orientation.destinationIndex(x: x, y: y+row, width: raw.width, height: raw.height) else { throw BatchCutoutRenderFailure(.unsupportedSource) }
                                let i = (row*raw.width+x)*4, o = index*4
                                target[o] = source[i]; target[o+1] = source[i+1]; target[o+2] = source[i+2]; target[o+3] = source[i+3]
                            } }
                        }
                    }
                }
            }
            return Raster(geometry: geometry, space: space, bytes: result)
        }
    }

    private static func aligned(_ mask: CIImage, width: Int, height: Int) throws -> CIImage {
        let bounds = mask.extent
        guard !bounds.isEmpty, !bounds.isInfinite, !bounds.isNull,
              bounds.minX.isFinite, bounds.minY.isFinite, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { throw BatchCutoutRenderFailure(.invalidMask) }
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        return mask.transformed(by: CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
            .clampedToExtent().transformed(by: CGAffineTransform(scaleX: target.width/bounds.width,
                                                                  y: target.height/bounds.height)).cropped(to: target)
    }

    /// Render a linear coverage band in the same CGImage top-left order as
    /// source raster bytes. Native asymmetric mask fixtures verify this
    /// Core Image bottom-left to CoreGraphics top-left conversion.
    private static func coverage(_ mask: CIImage, y: Int, h: Int, width: Int, height: Int,
                                 context: CIContext, buffer: inout [UInt8]) throws {
        guard let linear = CGColorSpace(name: CGColorSpace.linearSRGB),
              let strip = context.createCGImage(mask, from: CGRect(x: 0, y: height-y-h, width: width, height: h),
                                                format: .RGBA8, colorSpace: linear),
              strip.width == width, strip.height == h else { throw BatchCutoutRenderFailure(.invalidMask) }
        try buffer.withUnsafeMutableBytes { bytes in
            guard let ctx = CGContext(data: bytes.baseAddress, width: width, height: h, bitsPerComponent: 8,
                bytesPerRow: width*4, space: linear, bitmapInfo: bitmapInfo) else { throw BatchCutoutRenderFailure(.invalidMask) }
            ctx.setBlendMode(.copy); ctx.interpolationQuality = .none
            ctx.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: h))
        }
    }

    private static func apply(_ matte: CIImage, to raster: inout Raster, context: CIContext) throws -> PixelRect {
        let w = raster.geometry.width, h = raster.geometry.height
        let mask = try aligned(matte, width: w, height: h)
        var band = [UInt8](repeating: 0, count: w*4*min(h, bandRows))
        var left = w, top = h, right = -1, bottom = -1, clear = 0
        try raster.bytes.withUnsafeMutableBytes { output in
            let p = output.bindMemory(to: UInt8.self)
            for y in Swift.stride(from: 0, to: h, by: bandRows) {
                try Task.checkCancellation()
                let rows = min(bandRows, h-y)
                try autoreleasepool { try coverage(mask, y: y, h: rows, width: w, height: h, context: context, buffer: &band) }
                for row in 0..<rows { for x in 0..<w {
                    let i = ((y+row)*w+x)*4, m = band[(row*w+x)*4]
                    for component in 0..<4 { p[i+component] = BatchCutoutPixelMath.multiplyCoverage(p[i+component], m) }
                    if p[i+3] == 0 { clear += 1 }
                    else { left = min(left,x); top = min(top,y+row); right = max(right,x); bottom = max(bottom,y+row) }
                } }
            }
        }
        guard right >= left, bottom >= top else { throw BatchCutoutRenderFailure(.noForeground) }
        guard clear > 0 else { throw BatchCutoutRenderFailure(.invalidMask) }
        return PixelRect(x: left, y: top, width: right-left+1, height: bottom-top+1)
    }

    private static func padded(_ source: Raster, foreground: PixelRect, options: BatchCutoutOptions) throws -> Raster {
        guard let geometry = source.geometry.expectedOutput(options: options, foreground: foreground) else { throw BatchCutoutRenderFailure(.unsupportedSource) }
        let pad = options.radius + options.margin
        var data = Data(count: geometry.width * geometry.height * 4)
        try data.withUnsafeMutableBytes { target in
            try source.bytes.withUnsafeBytes { original in
                guard let to = target.baseAddress, let from = original.baseAddress else { throw BatchCutoutRenderFailure(.writeFailed) }
                for y in 0..<foreground.height {
                    try Task.checkCancellation()
                    to.advanced(by: ((y+pad)*geometry.width+pad)*4).copyMemory(
                        from: from.advanced(by: ((foreground.y+y)*source.geometry.width+foreground.x)*4), byteCount: foreground.width*4)
                }
            }
        }
        return Raster(geometry: geometry, space: source.space, bytes: data)
    }

    private static func outline(_ raster: inout Raster, radius: Int, context: CIContext) throws {
        let w = raster.geometry.width, h = raster.geometry.height
        var alpha = Data(count: w*h)
        alpha.withUnsafeMutableBytes { output in
            raster.bytes.withUnsafeBytes { input in
                let a = output.bindMemory(to: UInt8.self), p = input.bindMemory(to: UInt8.self)
                for i in 0..<a.count { a[i] = p[i*4+3] }
            }
        }
        guard let provider = CGDataProvider(data: alpha as CFData),
              let gray = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let filter = CIFilter(name: "CIMorphologyMaximum") else { throw BatchCutoutRenderFailure(.invalidMask) }
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        filter.setValue(CIImage(cgImage: gray, options: [.colorSpace: NSNull()]).clampedToExtent(), forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        guard let expanded = filter.outputImage?.cropped(to: bounds) else { throw BatchCutoutRenderFailure(.invalidMask) }
        var band = [UInt8](repeating: 0, count: w*4*min(h, bandRows))
        try raster.bytes.withUnsafeMutableBytes { output in
            let p = output.bindMemory(to: UInt8.self)
            for y in Swift.stride(from: 0, to: h, by: bandRows) {
                try Task.checkCancellation()
                let rows = min(bandRows, h-y)
                try autoreleasepool { try coverage(expanded, y: y, h: rows, width: w, height: h, context: context, buffer: &band) }
                for row in 0..<rows { for x in 0..<w {
                    let i = ((y+row)*w+x)*4, a = p[i+3], d = band[(row*w+x)*4]
                    guard let pixel = BatchCutoutPixelMath.whiteOutline(.init(red: p[i], green: p[i+1], blue: p[i+2], alpha: a), expandedAlpha: d)
                    else { throw BatchCutoutRenderFailure(.invalidMask) }
                    p[i] = pixel.red; p[i+1] = pixel.green; p[i+2] = pixel.blue; p[i+3] = pixel.alpha
                } }
            }
        }
    }

    /// ImageIO writes through a Core Graphics data consumer instead of an
    /// unbounded CFData or direct URL. The callback refuses over-budget bytes
    /// before writing, even when compression expands a large raster.
    private final class Sink {
        private let lock = NSLock()
        private let handle: FileHandle
        private let limit: Int64
        private var written: Int64 = 0
        private var error: Error?
        init(handle: FileHandle, limit: Int64) { self.handle = handle; self.limit = limit }
        func put(_ buffer: UnsafeRawPointer, _ count: Int) -> Int {
            lock.lock(); defer { lock.unlock() }
            guard error == nil, count >= 0, Int64(count) <= limit-written else {
                if error == nil { error = BatchCutoutDiskIssue.quotaExceeded }
                return 0
            }
            do { try handle.write(contentsOf: Data(bytes: buffer, count: count)); written += Int64(count); return count }
            catch { self.error = error; return 0 }
        }
        func finish() throws {
            lock.lock(); defer { lock.unlock() }
            if let error { throw error }; try handle.close()
        }
    }
    private static func writeBoundedPNG(_ image: CGImage, destination: URL, budget: Int64) throws {
        let fm = FileManager.default
        guard budget > 0, budget <= BatchCutoutJournal.maximumItemBytes, !fm.fileExists(atPath: destination.path),
              fm.createFile(atPath: destination.path, contents: nil) else { throw BatchCutoutRenderFailure(.writeFailed) }
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }
        let sink = Sink(handle: handle, limit: budget)
        var callbacks = CGDataConsumerCallbacks(putBytes: { info, buffer, count in
            guard let info else { return 0 }
            return Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue().put(buffer, count)
        }, releaseConsumer: nil)
        try withExtendedLifetime(sink) {
            guard let consumer = CGDataConsumer(info: Unmanaged.passUnretained(sink).toOpaque(), cbks: &callbacks),
                  let writer = CGImageDestinationCreateWithDataConsumer(consumer, UTType.png.identifier as CFString, 1, nil)
            else { throw BatchCutoutRenderFailure(.writeFailed) }
            CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
            let complete = CGImageDestinationFinalize(writer)
            try sink.finish()
            guard complete else { throw BatchCutoutRenderFailure(.writeFailed) }
        }
        try Task.checkCancellation()
    }
}

#if DEBUG
extension BatchCutoutRenderer {
    /// A native qualification-only seam. Normal application code has no
    /// synthetic fallback when the Vision request fails or finds no subject.
    static func diagnosticRender(source: URL, destination: URL, input: BatchCutoutInputReceipt,
                                 options: BatchCutoutOptions, byteBudget: Int64, mask: CIImage) throws -> BatchCutoutResultReceipt {
        try renderVerifiedMask(source: source, destination: destination, input: input,
                               options: options, byteBudget: byteBudget, mask: mask)
    }
}
#endif
