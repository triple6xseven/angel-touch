// SPDX-License-Identifier: MIT
import Foundation
import CoreGraphics
import EditingCore

struct GradeFrameMapping {
    /// Absolute bottom-left CI source pixels, including the full image for nil raw crop.
    let sourceCrop: CGRect
    /// From the cropped CI image's original coordinate system to CI canvas pixels.
    let sourceToCanvas: CGAffineTransform
    /// The projected crop's bounding rectangle, clipped to the output canvas.
    let destinationClip: CGRect
}

/// The sole native adapter from ClipGeometry's top-left raw→canvas coordinates
/// to the Core Image compositor. Crop first without re-zeroing the CI extent,
/// then transform, then clip to destination; never apply preferredTransform a
/// second time or reflect again. The portable core owns all mapping arithmetic.
enum GradeFrameGeometry {
    private enum Issue: LocalizedError {
        case invalidGeometry
        var errorDescription: String? { "The graded layer's source crop or canvas geometry is invalid." }
    }

    static func mapping(sourceSize: CGSize, canvasSize: CGSize, rawCrop: CGRect?,
                        rawToCanvas: CGAffineTransform) throws -> GradeFrameMapping {
        typealias Bridge = GradeCoordinateBridge
        let source = Bridge.Size(width: Double(sourceSize.width), height: Double(sourceSize.height))
        let canvas = Bridge.Size(width: Double(canvasSize.width), height: Double(canvasSize.height))
        // Use the raw size and origin, not CGRect's standardized minX/width,
        // so a malformed negative-size crop cannot become valid by normalization.
        let crop = rawCrop.map {
            Bridge.Rect(x: Double($0.origin.x), y: Double($0.origin.y),
                        width: Double($0.size.width), height: Double($0.size.height))
        }
        let transform = Bridge.Affine(a: Double(rawToCanvas.a), b: Double(rawToCanvas.b),
                                      c: Double(rawToCanvas.c), d: Double(rawToCanvas.d),
                                      tx: Double(rawToCanvas.tx), ty: Double(rawToCanvas.ty))
        guard let value = Bridge.mapping(sourceSize: source, canvasSize: canvas,
                                         rawCrop: crop, rawToCanvas: transform) else { throw Issue.invalidGeometry }
        func rect(_ value: Bridge.Rect) -> CGRect {
            CGRect(x: CGFloat(value.x), y: CGFloat(value.y),
                   width: CGFloat(value.width), height: CGFloat(value.height))
        }
        let t = value.sourceToCanvas
        return GradeFrameMapping(sourceCrop: rect(value.sourceCrop),
            sourceToCanvas: CGAffineTransform(a: CGFloat(t.a), b: CGFloat(t.b), c: CGFloat(t.c), d: CGFloat(t.d),
                                              tx: CGFloat(t.tx), ty: CGFloat(t.ty)),
            destinationClip: rect(value.destinationClip))
    }
}
