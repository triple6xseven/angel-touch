// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
import CoreGraphics
import CoreText
import UIKit
import EditingCore

private enum CaptionFrameIssue: LocalizedError {
    case canvasMismatch, invalidTick, invalidTexture

    var errorDescription: String? {
        switch self {
        case .canvasMismatch: return "A composed video frame does not match the caption export canvas."
        case .invalidTick: return "A composed video frame is outside the caption export timeline."
        case .invalidTexture: return "A prepared caption texture is invalid."
        }
    }
}

/// Immutable catalog of small, prepositioned Core Image textures. CIImage is
/// immutable and can be used across threads; no mutable CIContext, UIKit
/// object, animation or decoder surface is retained in this value. The
/// streaming writer owns the render context and pixel-buffer lifetime.
struct CaptionFrameOverlay: @unchecked Sendable {
    fileprivate struct Interval {
        let startTicks: Int64
        let endTicks: Int64
        let textureIndex: Int
    }

    let width: Int
    let height: Int
    let durationTicks: Int64
    fileprivate let intervals: [Interval]
    fileprivate let textures: [CIImage]
    fileprivate let dynamicScene: DynamicCaptionScene?

    /// The frame clock is in absolute project ticks, including leading and
    /// interior picture gaps. The interval boundaries are half-open.
    func hasCaption(atTick tick: Int64) -> Bool {
        if let dynamicScene { return !dynamicScene.plan.frameState(atProjectTick: tick).isEmpty }
        return activeInterval(atTick: tick) != nil
    }

    /// The input is already the native video-composed frame. The only image
    /// operation is source-over inside one active caption's small footprint.
    /// A frame with no caption returns the original CIImage without a filter,
    /// transform, color operation or full-canvas overlay.
    func composite(_ source: CIImage, atTick tick: Int64) throws -> CIImage {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        guard source.extent == canvas else { throw CaptionFrameIssue.canvasMismatch }
        guard tick >= 0, tick < durationTicks else { throw CaptionFrameIssue.invalidTick }
        if let dynamicScene {
            guard let overlay = try dynamicScene.overlay(atTick: tick) else { return source }
            return overlay.composited(over: source).cropped(to: canvas)
        }
        guard let interval = activeInterval(atTick: tick) else { return source }
        guard textures.indices.contains(interval.textureIndex) else { throw CaptionFrameIssue.invalidTexture }
        return textures[interval.textureIndex].composited(over: source).cropped(to: canvas)
    }

    private func activeInterval(atTick tick: Int64) -> Interval? {
        guard tick >= 0, tick < durationTicks else { return nil }
        // Upper-bound search: the last interval beginning <= tick. The
        // immutable plan is bounded to 256 ordered nonoverlapping intervals.
        var lower = 0, upper = intervals.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if intervals[middle].startTicks <= tick { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower > 0 else { return nil }
        let interval = intervals[lower - 1]
        return tick < interval.endTicks ? interval : nil
    }
}

/// Offline caption preparation only. Core Text rasterizes each distinct
/// string into a small content-sized bitmap, and no animation tool or
/// separate video compositor is involved. A streaming writer overlays
/// these textures on the existing native video-composed frames.
@MainActor
enum CaptionBurnRenderer {
    private enum Issue: LocalizedError {
        case invalidPlan, textDoesNotFit, surfaceBudget, cannotRender

        var errorDescription: String? {
            switch self {
            case .invalidPlan: return "The caption plan does not match a valid 30 fps export canvas."
            case .textDoesNotFit: return "A caption is too long to render legibly inside the safe area. Shorten it or export SRT."
            case .surfaceBudget: return "The caption textures exceed the export memory budget. Export a shorter montage or smaller canvas, or use SRT."
            case .cannotRender: return "A caption could not be rendered completely."
            }
        }
    }

    private struct Appearance {
        let fontFraction: CGFloat
        let weight: UIFont.Weight
        let color: UIColor
        let backing: UIColor?
        let shadow: Bool

        init(_ style: CaptionBurnStyle) {
            switch style {
            case .classic:
                fontFraction = 0.045
                weight = .semibold
                color = .white
                backing = UIColor(white: 0, alpha: 0.76)
                shadow = false
            case .bold:
                fontFraction = 0.050
                weight = .heavy
                color = UIColor(red: 1, green: 0.86, blue: 0.27, alpha: 1)
                backing = UIColor(white: 0, alpha: 0.88)
                shadow = false
            case .minimal:
                fontFraction = 0.043
                weight = .medium
                color = .white
                backing = nil
                shadow = true
            }
        }
    }

    private struct RasterLayout {
        let width: Int
        let height: Int
        let fontSize: CGFloat
        let frame: CTFrame
    }

    // Besides the limited model interval count, bound the *actual* small
    // RGBA textures and a conservative estimate of render surfaces. The
    // latter is a guardrail, not a claim about a device's native memory use.
    private static let maximumCaptionBytes = 48 * 1024 * 1024
    private static let maximumEstimatedBytes = 192 * 1024 * 1024

    /// New host entry point: dynamic preparation is deliberately drained on
    /// a single cancellable worker, leaving the editor actor responsive.
    /// Existing legacy export behavior remains unchanged.
    static func prepareAsync(_ plan: CaptionBurnPlan, renderSize: CGSize, frameDuration: CMTime) async throws -> CaptionFrameOverlay {
        guard let dynamic = plan.dynamic else { return try prepare(plan,renderSize:renderSize,frameDuration:frameDuration) }
        guard frameDuration.isNumeric, CMTimeCompare(frameDuration,CMTime(value:CaptionBurnPlan.frameTicks,timescale:Project.timescale)) == 0,
              let width = Int(exactly: Double(renderSize.width)), let height = Int(exactly: Double(renderSize.height)),
              dynamic.durationTicks == plan.durationTicks, plan.durationTicks <= CaptionBurnPlan.maximumDurationTicks else { throw Issue.invalidPlan }
        let scene = try await DynamicCaptionScene.prepareAsync(plan:dynamic,width:width,height:height)
        return CaptionFrameOverlay(width:width,height:height,durationTicks:plan.durationTicks,intervals:[],textures:[],dynamicScene:scene)
    }

    static func prepare(_ plan: CaptionBurnPlan, renderSize: CGSize,
                        frameDuration: CMTime) throws -> CaptionFrameOverlay {
        try Task.checkCancellation()
        guard frameDuration.isNumeric,
              CMTimeCompare(frameDuration, CMTime(value: CaptionBurnPlan.frameTicks,
                                                 timescale: Project.timescale)) == 0,
              let width = Int(exactly: Double(renderSize.width)),
              let height = Int(exactly: Double(renderSize.height)),
              width > 0, height > 0, width <= 4096, height <= 4096,
              plan.durationTicks > 0, plan.durationTicks <= CaptionBurnPlan.maximumDurationTicks,
              !plan.intervals.isEmpty, plan.intervals.count <= CaptionBurnPlan.maximumIntervals
        else { throw Issue.invalidPlan }

        if let dynamic = plan.dynamic {
            let scene = try DynamicCaptionScene.prepare(plan: dynamic, width: width, height: height)
            return CaptionFrameOverlay(width: width, height: height, durationTicks: plan.durationTicks,
                                       intervals: [], textures: [], dynamicScene: scene)
        }
        var orderedTexts: [String] = []
        var seenTexts = Set<String>()
        var previousEnd: Int64 = 0
        var textBytes = 0
        for interval in plan.intervals {
            let count = interval.text.utf8.count
            guard interval.startTicks >= previousEnd, interval.endTicks > interval.startTicks,
                  interval.endTicks <= plan.durationTicks,
                  interval.startTicks % CaptionBurnPlan.frameTicks == 0,
                  interval.endTicks % CaptionBurnPlan.frameTicks == 0 || interval.endTicks == plan.durationTicks,
                  count > 0, count <= CaptionBurnPlan.maximumTextUTF8Bytes,
                  !interval.text.utf8.contains(0),
                  !interval.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw Issue.invalidPlan }
            textBytes += count
            guard textBytes <= CaptionBurnPlan.maximumTotalTextUTF8Bytes else { throw Issue.invalidPlan }
            if seenTexts.insert(interval.text).inserted { orderedTexts.append(interval.text) }
            previousEnd = interval.endTicks
        }

        // All dimensions have a small validated upper bound before integer
        // multiplication. Three full-frame 4Bpp surfaces plus two copies of
        // each caption bitmap is an explicit conservative planning estimate.
        let canvasBytes = width * height * 4
        let estimatedBase = canvasBytes * 3
        guard estimatedBase <= maximumEstimatedBytes else { throw Issue.surfaceBudget }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        let appearance = Appearance(plan.style)
        let bottom = ceil(CGFloat(height) * 0.06)

        var retainedBytes = 0
        var textures: [CIImage] = []
        var textureIndices: [String: Int] = [:]
        textures.reserveCapacity(orderedTexts.count)
        textureIndices.reserveCapacity(orderedTexts.count)
        for text in orderedTexts {
            try Task.checkCancellation()
            let layout = try autoreleasepool {
                try makeLayout(text: text, appearance: appearance,
                               canvasWidth: width, canvasHeight: height)
            }
            let plannedBytes = layout.width * layout.height * 4
            guard retainedBytes + plannedBytes <= maximumCaptionBytes,
                  estimatedBase + 2 * (retainedBytes + plannedBytes) <= maximumEstimatedBytes
            else { throw Issue.surfaceBudget }

            // Unique text is rasterized exactly once, even if it recurs at
            // multiple disjoint times. No full-canvas bitmap per caption.
            let image = try autoreleasepool { try rasterize(layout, appearance: appearance) }
            let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
            guard !overflow, bytes > 0, retainedBytes + bytes <= maximumCaptionBytes,
                  estimatedBase + 2 * (retainedBytes + bytes) <= maximumEstimatedBytes
            else { throw Issue.surfaceBudget }
            retainedBytes += bytes

            // Core Image's video coordinate origin is bottom-left; place
            // the caption above the lower safe margin with integer pixels.
            // No layer-coordinate flip or animation-time mapping is needed.
            let texture = CIImage(cgImage: image)
            guard texture.extent.width == CGFloat(image.width),
                  texture.extent.height == CGFloat(image.height),
                  !texture.extent.isInfinite, !texture.extent.isNull
            else { throw Issue.cannotRender }
            let x = floor((CGFloat(width) - CGFloat(image.width)) / 2)
            let positioned = texture.transformed(by: CGAffineTransform(
                translationX: x - texture.extent.minX, y: bottom - texture.extent.minY))
            guard positioned.extent.minX >= canvas.minX,
                  positioned.extent.minY >= canvas.minY,
                  positioned.extent.maxX <= canvas.maxX,
                  positioned.extent.maxY <= canvas.maxY
            else { throw Issue.cannotRender }
            textureIndices[text] = textures.count
            textures.append(positioned)
        }
        try Task.checkCancellation()
        let intervals = try plan.intervals.map { interval -> CaptionFrameOverlay.Interval in
            guard let index = textureIndices[interval.text] else { throw Issue.invalidPlan }
            return CaptionFrameOverlay.Interval(startTicks: interval.startTicks,
                endTicks: interval.endTicks, textureIndex: index)
        }
        return CaptionFrameOverlay(width: width, height: height,
                                   durationTicks: plan.durationTicks,
                                   intervals: intervals, textures: textures, dynamicScene: nil)
    }

    /// Build a bounded Core Text frame and prove it includes the complete
    /// UTF-16 string. No lineLimit, tail truncation, or placeholder glyph
    /// substitution is introduced by this renderer.
    private static func makeLayout(text: String, appearance: Appearance,
                                   canvasWidth: Int, canvasHeight: Int) throws -> RasterLayout {
        let short = CGFloat(min(canvasWidth, canvasHeight))
        let maximumWidth = floor(CGFloat(canvasWidth) * 0.90)
        let maximumHeight = floor(CGFloat(canvasHeight) * 0.38)
        let preferred = max(12, short * appearance.fontFraction)
        let minimum = min(preferred, max(8, short * 0.018))
        var fontSize = preferred

        // Fixed attempts and a readability floor prevent pathological
        // strings from triggering unbounded layout or microscopic text.
        for _ in 0..<18 {
            try Task.checkCancellation()
            let uiFont = UIFont.systemFont(ofSize: fontSize, weight: appearance.weight)
            let font = CTFontCreateWithName(uiFont.fontName as CFString, fontSize, nil)
            let insetX = ceil(max(4, fontSize * (appearance.shadow ? 0.48 : 0.62)))
            let insetY = ceil(max(4, fontSize * (appearance.shadow ? 0.48 : 0.34)))
            let maxTextWidth = maximumWidth - 2 * insetX
            let maxTextHeight = maximumHeight - 2 * insetY

            if maxTextWidth >= 1, maxTextHeight >= 1 {
                let attributed = NSAttributedString(string: text, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): appearance.color.cgColor,
                    NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle()
                ])
                let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
                var fit = CFRange(location: 0, length: 0)
                let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                    framesetter, CFRange(location: 0, length: attributed.length), nil,
                    CGSize(width: maxTextWidth, height: maxTextHeight), &fit)
                if fit.location == 0, fit.length == attributed.length,
                   suggested.width.isFinite, suggested.height.isFinite,
                   suggested.width > 0, suggested.height > 0 {
                    let tightWidth = min(maxTextWidth, ceil(suggested.width) + 2)
                    // Leave room for leading/descenders and fallback Unicode
                    // glyphs beyond the basic suggested typographic height.
                    let tightHeight = min(maxTextHeight, ceil(suggested.height + fontSize * 0.18 + 2))
                    let extraHeight = min(maxTextHeight, ceil(tightHeight + fontSize * 0.8))
                    let candidates: [(CGFloat, CGFloat)] = [
                        (tightWidth, tightHeight), (maxTextWidth, tightHeight),
                        (tightWidth, extraHeight), (maxTextWidth, extraHeight)
                    ]
                    for (textWidth, textHeight) in candidates {
                        let rect = CGRect(x: insetX, y: insetY, width: textWidth, height: textHeight)
                        let path = CGPath(rect: rect, transform: nil)
                        let frame = CTFramesetterCreateFrame(framesetter,
                            CFRange(location: 0, length: attributed.length), path, nil)
                        let visible = CTFrameGetVisibleStringRange(frame)
                        guard visible.location == 0, visible.length == attributed.length else { continue }
                        // A single oversized glyph may be placed by a text
                        // engine even when wider than its line. Check the
                        // resulting typographic widths as a second fit guard.
                        guard let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty,
                              lines.allSatisfy({
                                  CTLineGetTypographicBounds($0, nil, nil, nil) <= Double(textWidth + 1)
                              })
                        else { continue }
                        let w = Int(ceil(textWidth + 2 * insetX))
                        let h = Int(ceil(textHeight + 2 * insetY))
                        guard w > 0, h > 0, CGFloat(w) <= maximumWidth, CGFloat(h) <= maximumHeight
                        else { continue }
                        return RasterLayout(width: w, height: h, fontSize: fontSize, frame: frame)
                    }
                }
            }
            if fontSize <= minimum { break }
            fontSize = max(minimum, fontSize * 0.86)
        }
        throw Issue.textDoesNotFit
    }

    private static func paragraphStyle() -> CTParagraphStyle {
        var alignment = CTTextAlignment.center
        var wrapping = CTLineBreakMode.byWordWrapping
        return withUnsafePointer(to: &alignment) { alignmentPointer in
            withUnsafePointer(to: &wrapping) { wrapPointer in
                let settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                            value: UnsafeRawPointer(alignmentPointer)),
                    CTParagraphStyleSetting(spec: .lineBreakMode, valueSize: MemoryLayout<CTLineBreakMode>.size,
                                            value: UnsafeRawPointer(wrapPointer))
                ]
                return settings.withUnsafeBufferPointer {
                    CTParagraphStyleCreate($0.baseAddress, $0.count)
                }
            }
        }
    }

    private static func rasterize(_ layout: RasterLayout, appearance: Appearance) throws -> CGImage {
        // Label the authored overlay with a stable SDR color space instead
        // of a device-dependent RGB profile. The writer owns the output
        // color space and preserves the native composed frame geometry.
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: layout.width, height: layout.height,
                                      bitsPerComponent: 8, bytesPerRow: layout.width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw Issue.cannotRender }
        let bounds = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
        context.clear(bounds)
        if let backing = appearance.backing {
            let corner = min(layout.fontSize * 0.42, CGFloat(min(layout.width, layout.height)) / 2)
            let rounded = CGPath(roundedRect: bounds, cornerWidth: corner, cornerHeight: corner, transform: nil)
            context.setFillColor(backing.cgColor)
            context.addPath(rounded)
            context.fillPath()
        }
        context.saveGState()
        context.textMatrix = .identity
        if appearance.shadow {
            context.setShadow(offset: CGSize(width: 0, height: -max(1, layout.fontSize * 0.08)),
                              blur: max(1, layout.fontSize * 0.16),
                              color: UIColor(white: 0, alpha: 0.85).cgColor)
        }
        CTFrameDraw(layout.frame, context)
        context.restoreGState()
        try Task.checkCancellation()
        guard let image = context.makeImage() else { throw Issue.cannotRender }
        return image
    }

}
