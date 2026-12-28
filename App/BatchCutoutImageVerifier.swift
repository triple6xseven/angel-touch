// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import EditingCore

/// Native file verification shared by staging, encoding and recovery. No
/// PhotoKit mutation, implicit resizing, or unqualified profile conversion.
/// A retained alpha summary must come from the *decoded* PNG, not a header.
enum BatchCutoutImageVerifier {
    enum Failure: LocalizedError {
        case unsupported, invalid, size
        var errorDescription: String? {
            switch self {
            case .unsupported: return "This image's original geometry, color profile or depth is not supported without conversion."
            case .invalid: return "The cutout file or its decoded image could not be verified."
            case .size: return "The image exceeds the bounded batch resource limit."
            }
        }
    }

    static let disk = BatchCutoutDiskVerifier(input: { url, receipt in
        do { return try inspectInput(url, batchID: receipt.batchID, itemID: receipt.itemID) == receipt }
        catch is Failure { return false } // corrupt/unsupported; IO permission errors still propagate
    }, result: { url, receipt in
        do { return try inspectResult(url, expected: receipt) }
        catch is Failure { return false }
    })

    static func identity(_ url: URL) throws -> BatchCutoutFileIdentity {
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, metadata.isRegularFile == true, metadata.isSymbolicLink == false,
              let size = metadata.fileSize, size > 0, Int64(size) <= BatchCutoutJournal.maximumItemBytes else { throw Failure.size }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256(), count = 0
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= size - count else { throw Failure.invalid }
            count += chunk.count; hash.update(data: chunk)
        }
        guard count == size, try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == size,
              let result = BatchCutoutFileIdentity(bytes: Int64(size), sha256: hex(hash.finalize())) else { throw Failure.invalid }
        return result
    }

    private static func hex<D: Digest>(_ digest: D) -> String { digest.map { String(format: "%02x", $0) }.joined() }
    static func color(_ space: CGColorSpace?) -> BatchCutoutColor? {
        guard let space, space.model == .rgb else { return nil }
        if space.name == CGColorSpace.sRGB { return .standardSRGB8 }
        // First qualification admits named SDR wide-gamut RGB only. Unknown
        // ICC transfer functions (including HDR/PQ/HLG) are not silently
        // rendered into an 8-bit SDR space.
        guard space.name == CGColorSpace.displayP3, let icc = space.copyICCData() else { return nil }
        return .embeddedRGB8(iccSHA256: hex(SHA256.hash(data: icc as Data)))
    }

    /// Full-size metadata and original profile. Decoding the image with
    /// caching disabled avoids retaining a second materialized full raster
    /// just to check the profile. Unsupported depth/HDR auxiliary data fails.
    static func inspectInput(_ url: URL, batchID: UUID, itemID: UUID) throws -> BatchCutoutInputReceipt {
        let file = try identity(url)
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
                  let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int,
                  let orientation = CGImagePropertyOrientation(rawValue: UInt32(exactly: properties[kCGImagePropertyOrientation] as? Int ?? 1) ?? 0)
            else { throw Failure.unsupported }
            let swapped = [.leftMirrored, .right, .rightMirrored, .left].contains(orientation)
            guard let geometry = BatchCutoutGeometry(width: swapped ? rawHeight : rawWidth, height: swapped ? rawWidth : rawHeight), geometry.validSource,
                  CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeDepth) == nil,
                  CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeDisparity) == nil,
                  CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) == nil,
                  let raw = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
                  raw.width == rawWidth, raw.height == rawHeight, raw.bitsPerComponent == 8,
                  let profile = color(raw.colorSpace) else { throw Failure.unsupported }
            return BatchCutoutInputReceipt(batchID: batchID, itemID: itemID, file: file, upright: geometry, color: profile)
        }
    }

    /// Verify PNG's actual tag, profile, orientation, full decode and alpha.
    /// A decoder silently defaulting to sRGB does not prove a tagged result.
    static func inspectResult(_ url: URL, expected: BatchCutoutResultReceipt) throws -> Bool {
        guard expected.isValid, try identity(url) == expected.file else { return false }
        let tags = try pngTags(url)
        return try autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetType(source).map({ $0 as String }) == UTType.png.identifier,
                  CGImageSourceGetCount(source) == 1,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil), decoded.bitsPerComponent == 8,
                  decoded.width == expected.output.width, decoded.height == expected.output.height,
                  color(decoded.colorSpace) == expected.color else { return false }
            switch expected.color {
            case .standardSRGB8: guard tags.sRGB || tags.icc else { return false }
            case .embeddedRGB8: guard tags.icc else { return false }
            }
            let summary = try alphaSummary(decoded)
            return summary.transparent == expected.transparentPixels && summary.nonzero == expected.nonzeroAlphaPixels
        }
    }

    /// Bounded chunk traversal with complete IEND and explicit profile tags.
    /// ImageIO remains the independent decoder and CRC/integrity authority.
    private static func pngTags(_ url: URL) throws -> (sRGB: Bool, icc: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 8, Int64(size) <= BatchCutoutJournal.maximumItemBytes,
              try handle.read(upToCount: 8) == Data([137,80,78,71,13,10,26,10]) else { throw Failure.invalid }
        var offset = 8, count = 0, icc = false, sRGB = false, ended = false
        while offset < size {
            try Task.checkCancellation()
            guard count < 10_000, size - offset >= 12,
                  let header = try handle.read(upToCount: 8), header.count == 8 else { throw Failure.invalid }
            let b = Array(header), length = b.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            let type = String(bytes: b[4..<8], encoding: .ascii)
            guard length <= size - offset - 12 else { throw Failure.invalid }
            if count == 0 { guard type == "IHDR", length == 13 else { throw Failure.invalid } }
            if type == "iCCP" { icc = true }
            if type == "sRGB" { sRGB = true }
            offset += 12 + length; count += 1
            try handle.seek(toOffset: UInt64(offset))
            if type == "IEND" { guard length == 0, offset == size else { throw Failure.invalid }; ended = true; break }
        }
        guard ended, !(icc && sRGB) else { throw Failure.invalid }
        return (sRGB, icc)
    }

    static func alphaSummary(_ image: CGImage) throws -> (transparent: Int, nonzero: Int) {
        guard let geometry = BatchCutoutGeometry(width: image.width, height: image.height), geometry.isValid,
              let space = image.colorSpace, space.model == .rgb else { throw Failure.invalid }
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return (0, image.width * image.height)
        default: break
        }
        let rows = min(64, image.height), stride = image.width * 4
        var buffer = [UInt8](repeating: 0, count: stride * rows)
        var transparent = 0
        for y in Swift.stride(from: 0, to: image.height, by: rows) {
            try Task.checkCancellation()
            let h = min(rows, image.height-y)
            guard let strip = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: h)) else { throw Failure.invalid }
            let clear = try buffer.withUnsafeMutableBytes { base -> Int in
                guard let context = CGContext(data: base.baseAddress, width: image.width, height: h, bitsPerComponent: 8,
                      bytesPerRow: stride, space: space,
                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
                else { throw Failure.invalid }
                context.setBlendMode(.copy)
                context.draw(strip, in: CGRect(x: 0, y: 0, width: image.width, height: h))
                let pixels = base.bindMemory(to: UInt8.self)
                return Swift.stride(from: 3, to: stride*h, by: 4).reduce(0) { $0 + (pixels[$1] == 0 ? 1 : 0) }
            }
            transparent += clear
        }
        return (transparent, image.width*image.height-transparent)
    }
}
