// SPDX-License-Identifier: MIT

/// Display-only geometry for a representative upright source sample. Reuse
/// CompositionGeometry rather than applying a second UI-specific crop rule.
public enum VisionFramingProjection {
    /// Mirrors the existing frameEdit transaction: only adding a new MultiView
    /// switches output to 1080 × 1920. A single crop or existing MultiView keeps
    /// the actual current canvas, including manually chosen square/landscape.
    public static func canvas(current: CanvasResolution, existing: ClipVisualLayout?,
                              draft: ClipVisualLayout) -> CanvasResolution {
        if existing?.webcam == nil, draft.webcam != nil,
           let portrait = CanvasResolution.standard(shortSide: 1080, portrait: true) {
            return portrait
        }
        return current
    }

    /// The sample resolution may be smaller than the original. This is the
    /// same normalized fit/fill policy and quantized shared boundary, not a
    /// guarantee of decoded export pixel identity.
    public static func placements(layout: ClipVisualLayout, sampleSize: EditingSize,
                                  canvas: CanvasResolution) -> [PlacedRegion]? {
        guard let outputSize = EditingSize(width: canvas.width, height: canvas.height) else { return nil }
        if let webcam = layout.webcam {
            let boundary = (layout.cameraFraction * Double(canvas.height)).rounded()
            guard boundary > 0, boundary < Double(canvas.height),
                  let stack = CompositionGeometry.portraitStack(webcam: webcam, gameplay: layout.primary,
                    cameraFraction: boundary / Double(canvas.height)) else { return nil }
            let placed = stack.compactMap {
                CompositionGeometry.place(source: $0.source, sourceSize: sampleSize,
                    destination: $0.destination, canvasSize: outputSize, mode: .fill)
            }
            return placed.count == stack.count ? placed : nil
        }
        guard let full = CanvasFrame(x: 0, y: 0, width: 1, height: 1),
              let placed = CompositionGeometry.place(source: layout.primary, sourceSize: sampleSize,
                destination: full, canvasSize: outputSize, mode: .fit) else { return nil }
        return [placed]
    }
}
