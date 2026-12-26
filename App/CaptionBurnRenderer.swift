// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import AVFoundation
import QuartzCore
import CoreGraphics
import CoreText
import UIKit
import EditingCore

/// Offline-only caption compositor. The caller must pass a new export-only
/// AVMutableVideoComposition, never the composition attached to AVPlayer.
/// The existing native video graph still produces all picture/audio timing;
/// this tool adds small caption textures as post-processing layers.
@MainActor
enum CaptionBurnRenderer {
    private enum Issue: LocalizedError {
        case invalidPlan, textDoesNotFit, surfaceBudget, cannotRender

        var errorDescription: String? {
            switch self {
            case .invalidPlan: return "The caption plan does not match a clean 30 fps export composition."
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

    static func apply(_ plan: CaptionBurnPlan, to visuals: AVMutableVideoComposition) throws {
        try Task.checkCancellation()
        guard visuals.animationTool == nil,
              CMTimeCompare(visuals.frameDuration, CMTime(value: CaptionBurnPlan.frameTicks,
                                                       timescale: Project.timescale)) == 0,
              let width = Int(exactly: Double(visuals.renderSize.width)),
              let height = Int(exactly: Double(visuals.renderSize.height)),
              width > 0, height > 0, width <= 4096, height <= 4096,
              plan.durationTicks > 0, plan.durationTicks <= CaptionBurnPlan.maximumDurationTicks,
              !plan.intervals.isEmpty, plan.intervals.count <= CaptionBurnPlan.maximumIntervals
        else { throw Issue.invalidPlan }

        var groups: [String: [CaptionBurnInterval]] = [:]
        var orderedTexts: [String] = []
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
            if groups[interval.text] == nil { orderedTexts.append(interval.text) }
            groups[interval.text, default: []].append(interval)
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

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let parent = CALayer()
        parent.frame = canvas
        let video = CALayer()
        video.frame = canvas
        let overlay = CALayer()
        overlay.frame = canvas
        // Use an explicit UIKit-like top-left geometry *only* for the
        // standalone caption subtree. Apple's animation-tool guidance
        // calls out this flipped-layer distinction on iOS. Never flip or
        // attach a UIView-backed layer to the composited video itself.
        overlay.isGeometryFlipped = true
        parent.addSublayer(video)
        parent.addSublayer(overlay)

        var retainedBytes = 0
        for text in orderedTexts {
            try Task.checkCancellation()
            guard let intervals = groups[text] else { throw Issue.invalidPlan }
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

            let layer = CALayer()
            layer.contents = image
            layer.contentsScale = 1
            layer.contentsGravity = .resize
            layer.frame = CGRect(x: floor((CGFloat(width) - CGFloat(image.width)) / 2),
                                 y: CGFloat(height) - bottom - CGFloat(image.height),
                                 width: CGFloat(image.width), height: CGFloat(image.height))
            layer.opacity = 0
            layer.add(try visibility(intervals, durationTicks: plan.durationTicks), forKey: "zxc-caption")
            overlay.addSublayer(layer)
        }
        try Task.checkCancellation()
        // The animation tool retains the parent layer tree through export.
        // Attach it only after every caption has fitted and rendered safely.
        visuals.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)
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
        guard let context = CGContext(data: nil, width: layout.width, height: layout.height,
                                      bitsPerComponent: 8, bytesPerRow: layout.width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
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

    /// A discrete keyframe sequence has one *more* keyTime than value (each
    /// value describes a half-open segment). Build all intervening gaps and
    /// an explicit zero-opacity tail after the project end. Adjacent spans
    /// of the same value merge without adding duplicate keyTimes.
    private static func visibility(_ intervals: [CaptionBurnInterval],
                                   durationTicks: Int64) throws -> CAKeyframeAnimation {
        let (scheduleEnd, overflow) = durationTicks.addingReportingOverflow(CaptionBurnPlan.frameTicks)
        guard !overflow, scheduleEnd > durationTicks else { throw Issue.invalidPlan }
        var boundaries: [Int64] = [0]
        var values: [NSNumber] = []

        func append(until end: Int64, visible: Bool) throws {
            guard let previous = boundaries.last, end >= previous else { throw Issue.invalidPlan }
            if end == previous { return }
            if values.last?.boolValue == visible {
                boundaries[boundaries.count - 1] = end
            } else {
                values.append(NSNumber(value: visible ? 1.0 : 0.0))
                boundaries.append(end)
            }
        }

        for interval in intervals {
            try append(until: interval.startTicks, visible: false)
            try append(until: interval.endTicks, visible: true)
        }
        try append(until: scheduleEnd, visible: false)
        guard boundaries.count == values.count + 1, boundaries.last == scheduleEnd
        else { throw Issue.invalidPlan }
        let timescale = Double(Project.timescale)
        let duration = Double(scheduleEnd) / timescale
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = values
        animation.keyTimes = boundaries.map { NSNumber(value: (Double($0) / timescale) / duration) }
        animation.calculationMode = .discrete
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        animation.beginTime = AVCoreAnimationBeginTimeAtZero
        animation.duration = duration
        animation.isRemovedOnCompletion = false
        animation.fillMode = .both
        return animation
    }
}
