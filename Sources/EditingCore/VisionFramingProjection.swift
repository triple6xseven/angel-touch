// SPDX-License-Identifier: MIT

/// Display-only geometry for a representative upright source sample. Reuse
/// CompositionGeometry rather than applying a second UI-specific crop rule.
public enum VisionFramingProjection {
    /// Reuse the same canvas admission as the editor's frameEdit. A newly
    /// stacked portrait sequence retains its deliberately chosen resolution.
    public static func canvas(current: CanvasResolution, existing: ClipVisualLayout?,
                              draft: ClipVisualLayout) -> CanvasResolution {
        guard let size = EditingSize(width: current.width, height: current.height) else { return current }
        let output = FramingInteraction.outputCanvas(current: size,
            enteringStack: existing?.webcam == nil && draft.webcam != nil)
        return CanvasResolution(width: output.width, height: output.height) ?? current
    }

    /// The sample resolution may be smaller than the original. This is the
    /// same normalized fit/fill policy and quantized shared boundary, not a
    /// guarantee of decoded export pixel identity.
    public static func placements(layout: ClipVisualLayout, sampleSize: EditingSize,
                                  canvas: CanvasResolution) -> [PlacedRegion]? {
        guard let outputSize = EditingSize(width: canvas.width, height: canvas.height) else { return nil }
        if layout.webcam != nil {
            guard let stack = CompositionGeometry.stackedViews(layout: layout, canvasSize: outputSize) else { return nil }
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
