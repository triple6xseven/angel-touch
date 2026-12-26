import Foundation
import CoreGraphics
import EditingCore

/// Converts user-facing, display-oriented crop regions to AVFoundation layer
/// instructions. Crop rectangles use source clean-aperture coordinates BEFORE
/// orientation; layer transforms already include orientation. Do not copy the
/// input preferredTransform onto the corresponding composition track as well.
///
/// Source/canvas coordinates are top-left with Y increasing downward. This
/// implementation supports ordinary square-pixel phone and screen captures.
/// For an explicit crop, the caller must provide the unrotated clean-aperture
/// pixel size (not presentation dimensions adjusted for non-square pixels).
enum ClipGeometry {
    struct Layer {
        let sourceCrop: CGRect?
        let transform: CGAffineTransform
    }

    private enum Issue: LocalizedError {
        case invalidGeometry, unsupportedCropOrientation, unsupportedPixelSize
        var errorDescription: String? {
            switch self {
            case .invalidGeometry:
                return "This clip's crop or display geometry is invalid."
            case .unsupportedCropOrientation:
                return "Cropping requires a right-angle or mirrored video orientation."
            case .unsupportedPixelSize:
                return "Cropping requires whole-pixel video and canvas dimensions."
            }
        }
    }

    /// The first layer is the front layer in AVFoundation's layer order.
    /// No visual edit: fit the entire display frame.
    /// Primary region only: fit the entire chosen crop (do not recrop it).
    /// Primary + webcam: fill two disjoint stacked regions, webcam on top.
    static func layers(
        layout: ClipVisualLayout?, naturalSize: CGSize,
        preferredTransform: CGAffineTransform, canvasSize: CGSize
    ) throws -> [Layer] {
        let w = naturalSize.width, h = naturalSize.height
        guard [w, h, canvasSize.width, canvasSize.height].allSatisfy({ $0.isFinite && $0 > 0 }),
              finite(preferredTransform)
        else { throw Issue.invalidGeometry }

        let rawBounds = CGRect(origin: .zero, size: naturalSize)
        // Retain full-frame handling for arbitrary nonsingular preferred
        // transforms. The crop API cannot represent a tilted rectangular ROI
        // in raw space without including unrelated pixels; reject that only
        // for explicit crop edits.
        guard let layout else {
            let determinant = preferredTransform.a * preferredTransform.d
                - preferredTransform.b * preferredTransform.c
            guard determinant.isFinite, determinant != 0 else { throw Issue.invalidGeometry }
            let display = rawBounds.applying(preferredTransform).standardized
            guard valid(display) else { throw Issue.invalidGeometry }
            let s = min(canvasSize.width / display.width, canvasSize.height / display.height)
            let tx = (preferredTransform.tx - display.minX) * s + (canvasSize.width - display.width * s) / 2
            let ty = (preferredTransform.ty - display.minY) * s + (canvasSize.height - display.height * s) / 2
            let transform = CGAffineTransform(
                a: preferredTransform.a * s, b: preferredTransform.b * s,
                c: preferredTransform.c * s, d: preferredTransform.d * s,
                tx: tx, ty: ty)
            guard s.isFinite, s > 0, finite(transform) else { throw Issue.invalidGeometry }
            return [Layer(sourceCrop: nil, transform: transform)]
        }

        // Accept the eight signed permutation matrices (all right-angle
        // rotations and their reflections); snap insignificant rounding noise.
        // Preferred translation cancels when display bounds are normalized;
        // compute from the linear matrix alone, even for shifted metadata.
        guard let orientation = cardinalTransform(preferredTransform)
        else { throw Issue.unsupportedCropOrientation }
        let bounds = rawBounds.applying(orientation).standardized
        guard valid(bounds) else { throw Issue.invalidGeometry }
        let display = CGAffineTransform(a: orientation.a, b: orientation.b,
                                        c: orientation.c, d: orientation.d,
                                        tx: -bounds.minX, ty: -bounds.minY)
        guard let sourceSize = integralSize(bounds.size), let outputSize = integralSize(canvasSize)
        else { throw Issue.unsupportedPixelSize }

        var placements: [PlacedRegion] = []
        func append(region: UnitRegion, frame: CanvasFrame, mode: LayerScaling) throws {
            guard let placed = CompositionGeometry.place(source: region,
                                                         sourceSize: sourceSize,
                                                         destination: frame,
                                                         canvasSize: outputSize,
                                                         mode: mode)
            else { throw Issue.invalidGeometry }
            placements.append(placed)
        }

        if let webcam = layout.webcam {
            // Quantize the shared output boundary once, not independently
            // for the two frames. Prevent a fractional pixel seam in export.
            guard layout.cameraFraction.isFinite,
                  layout.cameraFraction > 0, layout.cameraFraction < 1
            else { throw Issue.invalidGeometry }
            let boundary = (CGFloat(layout.cameraFraction) * canvasSize.height).rounded()
            guard boundary > 0, boundary < canvasSize.height,
                  let views = CompositionGeometry.portraitStack(
                    webcam: webcam, gameplay: layout.primary,
                    cameraFraction: Double(boundary / canvasSize.height))
            else { throw Issue.invalidGeometry }
            for view in views { try append(region: view.source, frame: view.destination, mode: .fill) }
        } else {
            guard let full = CanvasFrame(x: 0, y: 0, width: 1, height: 1)
            else { throw Issue.invalidGeometry }
            try append(region: layout.primary, frame: full, mode: .fit)
        }

        // Transform the oriented ROI inverse to a raw source rectangle. With a
        // signed permutation, the inverse's bounding rect describes the exact
        // region, even for rotated mirror metadata. Clamp subpixel roundoff.
        // Then map raw→display→canvas (not display→canvas alone).
        let inverse = display.inverted()
        return try placements.map { placed in
            let roi = rect(placed.source, in: bounds.size)
            let dst = rect(placed.destination, in: canvasSize)
            let source = roi.applying(inverse).standardized.intersection(rawBounds)
            guard valid(roi), valid(dst), valid(source) else { throw Issue.invalidGeometry }

            let sx = dst.width / roi.width, sy = dst.height / roi.height
            let transform = CGAffineTransform(
                a: display.a * sx, b: display.b * sy,
                c: display.c * sx, d: display.d * sy,
                tx: (display.tx - roi.minX) * sx + dst.minX,
                ty: (display.ty - roi.minY) * sy + dst.minY)
            guard sx.isFinite, sy.isFinite, sx > 0, sy > 0, finite(transform)
            else { throw Issue.invalidGeometry }

            // Match source crop to the actual destination bounding box, so a
            // bad transform or severely ill-conditioned/tiny ROI fails closed.
            let projected = source.applying(transform).standardized
            let tolerance = 1e-6 * max(1, canvasSize.width, canvasSize.height)
            guard valid(projected),
                  abs(projected.minX - dst.minX) <= tolerance,
                  abs(projected.minY - dst.minY) <= tolerance,
                  abs(projected.maxX - dst.maxX) <= tolerance,
                  abs(projected.maxY - dst.maxY) <= tolerance
            else { throw Issue.invalidGeometry }
            return Layer(sourceCrop: placed.source == .full ? nil : source, transform: transform)
        }
    }

    private static func finite(_ t: CGAffineTransform) -> Bool {
        [t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite)
    }

    private static func valid(_ r: CGRect) -> Bool {
        [r.minX, r.minY, r.maxX, r.maxY, r.width, r.height].allSatisfy(\.isFinite)
            && !r.isNull && !r.isInfinite && r.width > 0 && r.height > 0
    }

    private static func integralSize(_ s: CGSize) -> EditingSize? {
        guard let w = Int(exactly: Double(s.width)), let h = Int(exactly: Double(s.height))
        else { return nil }
        return EditingSize(width: w, height: h)
    }

    private static func rect(_ region: UnitRegion, in size: CGSize) -> CGRect {
        CGRect(x: CGFloat(region.x) * size.width, y: CGFloat(region.y) * size.height,
               width: CGFloat(region.width) * size.width, height: CGFloat(region.height) * size.height)
    }

    private static func cardinalTransform(_ t: CGAffineTransform) -> CGAffineTransform? {
        let epsilon: CGFloat = 1e-6
        func snap(_ v: CGFloat) -> CGFloat? {
            let n = v.rounded()
            return abs(v - n) <= epsilon && abs(n) <= 1 ? n : nil
        }
        guard let a = snap(t.a), let b = snap(t.b), let c = snap(t.c), let d = snap(t.d),
              abs(a) + abs(c) == 1, abs(b) + abs(d) == 1,
              abs(a) + abs(b) == 1, abs(c) + abs(d) == 1
        else { return nil }
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: 0, ty: 0)
    }
}
