// SPDX-License-Identifier: MIT
import Foundation

/// Portable coordinate bridge between the editor's top-left image geometry
/// and Core Image's bottom-left coordinates. No pixels, renderer or platform
/// geometry types are required; all values are in absolute image pixels.
public enum GradeCoordinateBridge {
    public struct Size: Equatable, Sendable {
        public let width: Double
        public let height: Double
        public init(width: Double, height: Double) { self.width = width; self.height = height }
    }

    public struct Rect: Equatable, Sendable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }
        public var maxX: Double { x + width }
        public var maxY: Double { y + height }
    }

    /// x' = a*x + c*y + tx, y' = b*x + d*y + ty, like CGAffineTransform.
    public struct Affine: Equatable, Sendable {
        public let a: Double
        public let b: Double
        public let c: Double
        public let d: Double
        public let tx: Double
        public let ty: Double
        public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
            self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
        }
        public static let identity = Affine(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
    }

    public struct Mapping: Equatable, Sendable {
        /// The exact absolute raw crop reflected vertically into source-space CI coordinates.
        public let sourceCrop: Rect
        /// Apply to the cropped (not origin-translated) CI image.
        public let sourceToCanvas: Affine
        /// Bounding rectangle of the transformed crop, intersected with the canvas.
        /// For an arbitrary affine transform, pixels outside its parallelogram
        /// still remain transparent; clipping the bbox does not fill them.
        public let destinationClip: Rect
    }

    private struct Point {
        let x: Double
        let y: Double
    }

    /// Convert one top-left raw-crop + raw→canvas transform to bottom-left
    /// source and destination geometry. `nil` crop means the full source.
    /// Reject malformed geometry, noncontained crops, singular transforms,
    /// arithmetic overflow and wholly invisible projected regions.
    public static func mapping(sourceSize: Size, canvasSize: Size, rawCrop: Rect?,
                               rawToCanvas t: Affine) -> Mapping? {
        let sw = sourceSize.width, sh = sourceSize.height
        let cw = canvasSize.width, ch = canvasSize.height
        guard [sw, sh, cw, ch].allSatisfy({ $0.isFinite && $0 > 0 }), finite(t) else { return nil }
        let det = t.a * t.d - t.b * t.c
        guard det.isFinite, det != 0 else { return nil }
        let raw = rawCrop ?? Rect(x: 0, y: 0, width: sw, height: sh)
        guard valid(raw), raw.x >= 0, raw.y >= 0, raw.maxX <= sw, raw.maxY <= sh else { return nil }

        // FlipOut * T * FlipSrc. The source crop keeps its absolute pixel
        // position; no extra translation to the crop's origin is needed.
        // Both reflection heights are the FULL source/canvas heights, not the
        // crop height, visible bbox height or oriented display dimensions.
        let source = Rect(x: raw.x, y: sh - raw.maxY, width: raw.width, height: raw.height)
        let transform = Affine(a: t.a, b: -t.b, c: -t.c, d: t.d,
                               tx: t.tx + t.c * sh, ty: ch - t.ty - t.d * sh)
        guard valid(source), finite(transform) else { return nil }
        let corners = [Point(x: source.x, y: source.y), Point(x: source.maxX, y: source.y),
                       Point(x: source.maxX, y: source.maxY), Point(x: source.x, y: source.maxY)]
            .map { p in Point(x: transform.a * p.x + transform.c * p.y + transform.tx,
                              y: transform.b * p.x + transform.d * p.y + transform.ty) }
        guard corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let left = corners.map(\.x).min(), let right = corners.map(\.x).max(),
              let bottom = corners.map(\.y).min(), let top = corners.map(\.y).max(),
              right > left, top > bottom else { return nil }
        let clippedLeft = max(0, left), clippedRight = min(cw, right)
        let clippedBottom = max(0, bottom), clippedTop = min(ch, top)
        let destination = Rect(x: clippedLeft, y: clippedBottom,
                               width: clippedRight - clippedLeft, height: clippedTop - clippedBottom)
        guard valid(destination) else { return nil }

        // Clip the actual convex image polygon as well, not only its bbox.
        // For a non-cardinal affine it is possible for the bbox to cross a
        // canvas corner while the transformed image covers no visible area.
        guard intersectsWithArea(corners, width: cw, height: ch) else { return nil }
        return Mapping(sourceCrop: source, sourceToCanvas: transform, destinationClip: destination)
    }

    private static func finite(_ t: Affine) -> Bool {
        [t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite)
    }

    private static func valid(_ r: Rect) -> Bool {
        [r.x, r.y, r.width, r.height, r.maxX, r.maxY].allSatisfy(\.isFinite)
            && r.width > 0 && r.height > 0 && r.maxX > r.x && r.maxY > r.y
    }

    /// Sutherland–Hodgman clipping of a four-corner affine image against a
    /// rectangular canvas. Constant work (at most eight clipped vertices).
    private static func intersectsWithArea(_ points: [Point], width: Double, height: Double) -> Bool {
        var polygon = points
        for (vertical, boundary, lower) in [(true, 0.0, true), (true, width, false),
                                             (false, 0.0, true), (false, height, false)] {
            guard let first = polygon.last else { return false }
            var previous = first
            var next: [Point] = []
            func coordinate(_ point: Point) -> Double { vertical ? point.x : point.y }
            func inside(_ point: Point) -> Bool {
                lower ? coordinate(point) >= boundary : coordinate(point) <= boundary
            }
            for current in polygon {
                let a = inside(previous), b = inside(current)
                if a != b {
                    let p = coordinate(previous), q = coordinate(current)
                    let span = q - p
                    guard span.isFinite, span != 0 else { return false }
                    let fraction = (boundary - p) / span
                    guard fraction.isFinite, fraction >= 0, fraction <= 1 else { return false }
                    // Interpolate the orthogonal coordinate and place the
                    // clipped coordinate exactly on its known canvas edge.
                    let other = vertical
                        ? (1 - fraction) * previous.y + fraction * current.y
                        : (1 - fraction) * previous.x + fraction * current.x
                    guard other.isFinite else { return false }
                    next.append(vertical ? Point(x: boundary, y: other) : Point(x: other, y: boundary))
                }
                if b { next.append(current) }
                previous = current
            }
            polygon = next
        }
        guard polygon.count >= 3, let first = polygon.first else { return false }
        // Compute normalized triangle areas relative to the first point. The
        // clipped points lie inside the canvas; normalization prevents area
        // products overflowing for a large but finite canvas. Touching only
        // at an edge/corner is zero area, not a renderable intersection.
        var twiceArea = 0.0
        for i in 1..<(polygon.count - 1) {
            let a = polygon[i], b = polygon[i + 1]
            let ax = (a.x - first.x) / width, ay = (a.y - first.y) / height
            let bx = (b.x - first.x) / width, by = (b.y - first.y) / height
            twiceArea += ax * by - ay * bx
        }
        return twiceArea.isFinite && twiceArea != 0
    }
}
