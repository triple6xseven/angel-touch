// SPDX-License-Identifier: MIT
import SwiftUI
import CoreImage

/// Small, transient visualization of a committed Vision result. It never
/// becomes part of the edit, undo history, exported pixels, or progress state.
struct MaskRevealFrame: Sendable {
    let id = UUID()
    let fill: CGImage
    let contour: CGImage
    var previous: CGImage? = nil
}

/// Small publication gate used by the session and exercised by the native
/// smoke. Returning to a tool or turning Reduce Motion off cannot revive an
/// old result. A new accepted selection must obtain a fresh token.
struct MaskRevealGate {
    private(set) var token = UUID()
    private(set) var enabled = true

    mutating func invalidate() { token = UUID() }

    mutating func setEnabled(_ value: Bool) {
        enabled = value
        if !value { invalidate() }
    }

    func admits(_ candidate: UUID) -> Bool {
        enabled && token == candidate
    }
}

enum MaskReveal {
    static let maximumSide: CGFloat = 384
    private static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// A finite, already framed grayscale coverage image; derive both layers
    /// from this same matte, not from final composited image alpha.
    static func layers(_ matte: CIImage) throws -> (fill: CIImage, contour: CIImage) {
        let extent = matte.extent
        guard !extent.isEmpty, !extent.isInfinite, !extent.isNull,
              extent.width.isFinite, extent.height.isFinite else {
            throw StudioIssue.mask
        }
        let scale = min(1, maximumSide / max(extent.width, extent.height))
        let size = CGSize(width: max(1, floor(extent.width * scale)),
                          height: max(1, floor(extent.height * scale)))
        let bounds = CGRect(origin: .zero, size: size)
        let coverage = matte.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: size.width / extent.width,
                                               y: size.height / extent.height))
            .cropped(to: bounds)
        // Explicit single-channel data avoids getting an opaque rectangular
        // overlay from grayscale-as-alpha assumptions. One bounded 3×3
        // min/max pass; no morphology, Vision or CI render per animation frame.
        let w = Int(size.width), h = Int(size.height)
        var samples = [UInt8](repeating: 0, count: w * h)
        try Task.checkCancellation()
        samples.withUnsafeMutableBytes { raw in
            if let address = raw.baseAddress {
                context.render(coverage, toBitmap: address, rowBytes: w,
                               bounds: bounds, format: .L8, colorSpace: nil)
            }
        }
        var gradient = [UInt8](repeating: 0, count: samples.count)
        for y in 0..<h {
            try Task.checkCancellation()
            for x in 0..<w {
                var low: UInt8 = 255
                var high: UInt8 = 0
                for row in max(0, y - 1)...min(h - 1, y + 1) {
                    for col in max(0, x - 1)...min(w - 1, x + 1) {
                        let value = samples[row * w + col]
                        low = min(low, value)
                        high = max(high, value)
                    }
                }
                gradient[y * w + x] = high - low
            }
        }
        let edges = CIImage(bitmapData: Data(gradient), bytesPerRow: w, size: size,
                            format: .L8, colorSpace: nil)
        let reduced = CIImage(bitmapData: Data(samples), bytesPerRow: w, size: size,
                              format: .L8, colorSpace: nil)
        func tint(_ mask: CIImage, _ color: CIColor) -> CIImage {
            CIImage(color: color).cropped(to: bounds).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: bounds),
                kCIInputMaskImageKey: mask
            ]).cropped(to: bounds)
        }
        return (tint(reduced, CIColor(red: 0.1, green: 0.85, blue: 1, alpha: 0.22)),
                tint(edges, CIColor(red: 0.35, green: 1, blue: 0.95, alpha: 1)))
    }
}

struct MaskRevealOverlay: View {
    let frame: MaskRevealFrame
    let finished: (UUID) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var phase: CGFloat = 0
    @State private var opacity: Double = 1

    var body: some View {
        GeometryReader { proxy in
            if !reduceMotion && scenePhase == .active {
                ZStack(alignment: .top) {
                    if let previous = frame.previous {
                        ZStack {
                            TransparencyGrid()
                            Image(decorative: previous, scale: 1).resizable().interpolation(.high)
                        }
                        .mask(alignment: .bottom) {
                            Rectangle().frame(height: proxy.size.height * (1 - phase))
                        }
                    }
                    ZStack {
                        Image(decorative: frame.fill, scale: 1).resizable().interpolation(.medium)
                        Image(decorative: frame.contour, scale: 1).resizable().interpolation(.medium)
                    }
                    .mask(alignment: .top) { Rectangle().frame(height: proxy.size.height * phase) }
                    LinearGradient(colors: [.clear, .cyan.opacity(0.65), .white, .cyan.opacity(0.65), .clear],
                                   startPoint: .top, endPoint: .bottom)
                        .frame(height: 7)
                        .offset(y: max(0, proxy.size.height * phase - 3.5))
                }
                .opacity(opacity)
                .clipped()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: frame.id) {
            guard !reduceMotion, scenePhase == .active else { finished(frame.id); return }
            phase = 0
            opacity = 1
            withAnimation(.easeInOut(duration: 0.8)) { phase = 1 }
            try? await Task.sleep(for: .milliseconds(850))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { opacity = 0 }
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            finished(frame.id)
        }
        .onChange(of: reduceMotion) { _, value in if value { finished(frame.id) } }
        .onChange(of: scenePhase) { _, value in if value != .active { finished(frame.id) } }
        .onDisappear { finished(frame.id) }
    }
}
