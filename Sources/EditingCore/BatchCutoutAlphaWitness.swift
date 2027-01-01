// SPDX-License-Identifier: MIT
import Foundation

/// Complete decoded nonzero-alpha witness in upright top-left coordinates.
/// No media decoding, color conversion, persistence, or source identity claim.
public struct BatchCutoutAlphaSummary: Equatable, Sendable {
    public let geometry: BatchCutoutGeometry
    public let transparent: Int
    public let nonzero: Int
    public let bounds: PixelRect?

    /// The published transparent PNG must have exactly the claimed source
    /// support. A sticker must preserve that support at its padded placement
    /// and leave the entire requested outer margin clear. No particular
    /// outline footprint (disk versus square or soft alpha) is invented.
    public func matches(_ receipt: BatchCutoutResultReceipt) -> Bool {
        guard receipt.isValid, geometry == receipt.output,
              transparent == receipt.transparentPixels, nonzero == receipt.nonzeroAlphaPixels,
              let bounds else { return false }
        if receipt.options.style == .transparentPNG { return bounds == receipt.foreground }
        let margin = receipt.options.margin
        let pad = margin + receipt.options.radius
        let right = bounds.x + bounds.width, bottom = bounds.y + bounds.height
        return bounds.x >= margin && bounds.y >= margin &&
            right <= geometry.width - margin && bottom <= geometry.height - margin &&
            bounds.x <= pad && bounds.y <= pad &&
            right >= pad + receipt.foreground.width && bottom >= pad + receipt.foreground.height
    }
}

/// Feed already decoded, packed RGBA8 rows in order. This replaces a count-
/// only loop, retaining O(1) state and no raster or per-pixel allocation.
/// The caller owns decoding and must establish top-left row order on device.
public struct BatchCutoutAlphaWitness: Sendable {
    public static let maximumBandRows = 64
    public let geometry: BatchCutoutGeometry
    private var nextRow = 0
    private var occupied = 0
    private var left: Int
    private var top: Int
    private var right = -1
    private var bottom = -1

    public init?(geometry: BatchCutoutGeometry) {
        guard geometry.isValid else { return nil }
        self.geometry = geometry
        left = geometry.width
        top = geometry.height
    }

    /// Reject skipped, duplicated, oversized or incomplete bands without
    /// altering the witness. Cancellation is checked before and after each
    /// bounded band, so a partially consumed band cannot be committed.
    public mutating func appendRGBA(_ bytes: UnsafeBufferPointer<UInt8>, startRow: Int, rowCount: Int) throws -> Bool {
        try Task.checkCancellation()
        guard startRow == nextRow, rowCount > 0, rowCount <= Self.maximumBandRows,
              rowCount <= geometry.height - nextRow,
              bytes.count == geometry.width * rowCount * 4 else { return false }
        var candidate = self
        for y in 0..<rowCount {
            let row = y * geometry.width * 4
            var first = geometry.width, last = -1
            for x in 0..<geometry.width where bytes[row + x * 4 + 3] != 0 {
                candidate.occupied += 1
                first = min(first, x); last = x
            }
            if last >= 0 {
                candidate.left = min(candidate.left, first); candidate.right = max(candidate.right, last)
                candidate.top = min(candidate.top, startRow + y); candidate.bottom = startRow + y
            }
        }
        candidate.nextRow += rowCount
        try Task.checkCancellation()
        self = candidate
        return true
    }

    public func finish() -> BatchCutoutAlphaSummary? {
        guard nextRow == geometry.height else { return nil }
        let rect = occupied == 0 ? nil : PixelRect(x: left, y: top, width: right-left+1, height: bottom-top+1)
        return .init(geometry: geometry, transparent: geometry.width*geometry.height-occupied, nonzero: occupied, bounds: rect)
    }
}
