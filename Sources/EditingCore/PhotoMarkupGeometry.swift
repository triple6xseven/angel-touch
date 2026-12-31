// SPDX-License-Identifier: MIT
import Foundation

/// Maps upright source pixels into the same integer output rectangle as
/// PhotoEdit. Annotations are independent of crop, rotation and mirroring.
public struct PhotoMarkupGeometry: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let crop: PixelRect
    public let a, b, c, d, tx, ty: Double

    public init?(edit: PhotoEdit, width: Int, height: Int) {
        guard width > 0, height > 0,
              let crop = edit.cropRect(width: width, height: height) else { return nil }
        let edit = edit.normalized
        let w = Double(width), h = Double(height)
        var m: (Double, Double, Double, Double, Double, Double)
        switch edit.quarterTurns {
        case 0: m = (1, 0, 0, 1, 0, 0)
        case 1: m = (0, 1, -1, 0, h, 0)
        case 2: m = (-1, 0, 0, -1, w, h)
        default: m = (0, -1, 1, 0, 0, w)
        }
        if edit.mirrored {
            m.0 = -m.0; m.2 = -m.2
            m.4 = (edit.quarterTurns.isMultiple(of: 2) ? w : h) - m.4
        }
        self.width = width; self.height = height; self.crop = crop
        a = m.0; b = m.1; c = m.2; d = m.3
        tx = m.4 - Double(crop.x); ty = m.5 - Double(crop.y)
    }

    /// May be outside the visible output when a later crop hides a mark.
    public func outputPoint(_ point: MarkupPoint) -> (x: Double, y: Double) {
        let x = point.x * Double(width), y = point.y * Double(height)
        return (a*x + c*y + tx, b*x + d*y + ty)
    }

    /// A touch in the current output is mapped back to the original source.
    public func sourcePoint(x: Double, y: Double) -> MarkupPoint? {
        guard x.isFinite, y.isFinite, (0...Double(crop.width)).contains(x),
              (0...Double(crop.height)).contains(y) else { return nil }
        // Orthogonal cardinal transform, determinant ±1: transpose inverse.
        let u = x - tx, v = y - ty
        return MarkupPoint(x: (a*u + b*v) / Double(width),
                           y: (c*u + d*v) / Double(height))
    }
}
