// SPDX-License-Identifier: MIT
import Foundation
@preconcurrency import CoreImage
import CoreText
import CoreGraphics
import EditingCore

private enum DynamicCaptionRenderIssue: LocalizedError {
    case canvas, layout, memory, overlap, texture
    var errorDescription: String? {
        switch self {
        case .canvas: return "Dynamic captions require a supported video canvas up to UHD."
        case .layout: return "A caption cannot fit the chosen safe area and line limit. Edit its text, size, or style."
        case .memory: return "Caption textures exceed the bounded rendering budget. Shorten this montage."
        case .overlap: return "Simultaneous captions cannot fit the safe area without overlapping. Adjust their positions or size."
        case .texture: return "The caption texture could not be verified."
        }
    }
}

/// Shared immutable Core Text / Core Image scene. The native exporter and
/// viewport preview consume the same glyph masks, page placements and frame
/// clock. Only authored, cropped foreground textures are retained, never
/// a video frame or a new raster per animation frame.
struct DynamicCaptionScene: @unchecked Sendable {
    struct PageKey: Hashable { let clip: UUID; let cue: UUID }
    struct Accent {
        let identity: DynamicCaptionOccurrence
        let image: CIImage // in local page coordinates, cropped to nonzero alpha
    }
    struct Texture {
        let base: CIImage
        let accents: [Accent]
        let style: DynamicCaptionStyle
    }
    let plan: DynamicCaptionTimeline
    let width: Int
    let height: Int
    let safeArea: CGRect
    let retainedTextureBytes: Int
    private let textures: [PageKey: Texture]
    private static let maximumTextureBytes = 48 * 1024 * 1024
    private static let maximumSurfaceEstimate = 192 * 1024 * 1024

    static func prepare(plan: DynamicCaptionTimeline, width: Int, height: Int) throws -> Self {
        try Task.checkCancellation()
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              let resolution = CanvasResolution(width: width, height: height), !resolution.exceedsUHD,
              plan.durationTicks > 0 else { throw DynamicCaptionRenderIssue.canvas }
        let w = CGFloat(width), h = CGFloat(height)
        // Social portrait keeps extra clearance at the bottom/top; landscape
        // and square use a wider working area. Anchors are confined here.
        let x = ceil(w * (h > w ? 0.09 : 0.07))
        let bottom = ceil(h * (h > w ? 0.16 : 0.09))
        let top = ceil(h * (h > w ? 0.10 : 0.08))
        let safe = CGRect(x: x, y: bottom, width: w-2*x, height: h-bottom-top)
        guard safe.width > 0, safe.height > 0 else { throw DynamicCaptionRenderIssue.canvas }
        var textures: [PageKey: Texture] = [:], retained = 0, rasterWork = 0
        let baseEstimate = width * height * 4 * 3
        guard baseEstimate < maximumSurfaceEstimate else { throw DynamicCaptionRenderIssue.memory }
        func account(_ image: CGImage) throws {
            let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
            guard !overflow, bytes > 0, bytes <= maximumTextureBytes-retained,
                  baseEstimate + 2*(retained+bytes) <= maximumSurfaceEstimate else { throw DynamicCaptionRenderIssue.memory }
            retained += bytes
        }
        for page in plan.pages {
            try Task.checkCancellation()
            let composed = try Composed(page.groups, characterLimit: page.style.lineCharacterLimit)
            let layout = try Layout.make(text: composed.text, style: page.style,
                                         canvasShort: min(w,h), safe: safe)
            let pixels = layout.width*layout.height
            let passes = page.legacy ? 1 : composed.runs.count+1
            // Bound total pixel work and temporary full-page buffers before
            // allocation, not only the retained cropped texture catalog.
            let (work,overflow) = pixels.multipliedReportingOverflow(by:passes)
            guard !overflow, work <= 100_000_000-rasterWork,
                  baseEstimate + 2*retained + pixels*4*3 <= maximumSurfaceEstimate else { throw DynamicCaptionRenderIssue.memory }
            rasterWork += work
            let base = try autoreleasepool { try layout.raster(style: page.style, active: nil, text: composed.text) }
            try account(base)
            var accents: [Accent] = []
            for run in composed.runs where !page.legacy {
                try Task.checkCancellation()
                guard baseEstimate + 2*retained + pixels*4*3 <= maximumSurfaceEstimate else { throw DynamicCaptionRenderIssue.memory }
                let (image, rect) = try autoreleasepool {
                    let full = try layout.raster(style: page.style, active: run.range, text: composed.text)
                    return try cropAlpha(full)
                }
                try account(image)
                let placed = CIImage(cgImage: image).transformed(by: .init(translationX: rect.minX, y: rect.minY))
                accents.append(.init(identity: run.identity, image: placed))
            }
            let key = PageKey(clip: page.clipID, cue: page.cueID)
            guard textures.updateValue(.init(base: CIImage(cgImage: base), accents: accents, style: page.style), forKey: key) == nil else {
                throw DynamicCaptionRenderIssue.texture
            }
        }
        let scene = Self(plan: plan, width: width, height: height, safeArea: safe,
                         retainedTextureBytes: retained, textures: textures)
        // Validate every distinct simultaneous page set before writing a
        // movie, rather than discovering a collision partway through it.
        let boundaries = Set(plan.pages.flatMap { [$0.timeline.lowerBound, $0.timeline.upperBound] })
        for tick in boundaries.sorted() {
            try Task.checkCancellation()
            _ = try scene.placements(for: plan.state(atProjectTick: tick))
        }
        return scene
    }

    struct VisualKey: Hashable, Sendable {
        struct Active: Hashable, Sendable { let identity: DynamicCaptionOccurrence; let phase: Int }
        struct Page: Hashable, Sendable { let clip: UUID; let cue: UUID; let active: [Active] }
        let pages: [Page]
    }
    private static func phase(_ emphasis: Double) -> Int { max(13,min(20,Int((emphasis*20).rounded()))) }
    /// A stable visual state avoids canceling an identical preview render on
    /// every frame. Quantization is shared with the export shader below.
    func visualKey(atTick tick: Int64, reduceMotion: Bool) -> VisualKey {
        .init(pages: plan.frameState(atProjectTick:tick,reduceMotion:reduceMotion).map { page in
            .init(clip:page.clipID,cue:page.cueID,active:page.runs.filter(\.isActive).map {
                .init(identity:$0.identity,phase:Self.phase($0.emphasis))
            })
        })
    }

    static func prepareAsync(plan: DynamicCaptionTimeline, width: Int, height: Int) async throws -> Self {
        let worker = Task.detached(priority:.userInitiated) { try Self.prepare(plan:plan,width:width,height:height) }
        return try await withTaskCancellationHandler(operation: {
            let scene = try await worker.value
            try Task.checkCancellation()
            return scene
        }, onCancel: { worker.cancel() })
    }

    private struct Placement { let state: DynamicCaptionPageState; let texture: Texture; let rect: CGRect }
    private func placements(for states: [DynamicCaptionPageState]) throws -> [Placement] {
        var result: [Placement] = []
        for state in states {
            guard let texture = textures[PageKey(clip: state.clipID, cue: state.cueID)] else { throw DynamicCaptionRenderIssue.texture }
            let size = texture.base.extent.size
            guard size.width <= safeArea.width, size.height <= safeArea.height else { throw DynamicCaptionRenderIssue.layout }
            let style = texture.style
            let x = floor(safeArea.minX + (safeArea.width-size.width) * CGFloat(style.horizontalPosition)/1000)
            let desiredY = floor(safeArea.maxY - size.height - (safeArea.height-size.height) * CGFloat(style.verticalPosition)/1000)
            var rect = CGRect(x: x, y: desiredY, width: size.width, height: size.height)
            // Stable track order; overlapping anchored captions stack above
            // previously placed ones. Refuse rather than clip or hide text.
            for _ in 0...result.count {
                let conflicts = result.filter { $0.rect.insetBy(dx: -2, dy: -2).intersects(rect) }
                if conflicts.isEmpty { break }
                rect.origin.y = ceil(conflicts.map { $0.rect.maxY }.max()! + 4)
            }
            guard safeArea.contains(rect), !result.contains(where: { $0.rect.intersects(rect) }) else { throw DynamicCaptionRenderIssue.overlap }
            result.append(.init(state: state, texture: texture, rect: rect))
        }
        return result
    }

    /// One cropped transparent layer at the actual video frame time. Never
    /// generates a full-canvas bitmap for an inactive caption. The reduced
    /// motion override is intended for viewport accessibility only; export
    /// uses the persisted style animation (choose None for a static movie).
    func overlay(atTick tick: Int64, reduceMotion: Bool = false) throws -> CIImage? {
        let states = plan.frameState(atProjectTick: tick, reduceMotion: reduceMotion)
        var result: CIImage?
        for placed in try placements(for: states) {
            let transform = CGAffineTransform(translationX: placed.rect.minX, y: placed.rect.minY)
            var image = placed.texture.base
            for run in placed.state.runs where run.isActive {
                guard let accent = placed.texture.accents.first(where: { $0.identity == run.identity }) else { throw DynamicCaptionRenderIssue.texture }
                // The glyph geometry is unchanged. Animate accent intensity
                // inside the admitted interval, preserving a visible minimum.
                let p: Double
                let level = Double(Self.phase(run.emphasis))/20.0
                let fraction = max(0,min(1,(level-0.65)/0.35))
                switch reduceMotion ? .none : placed.texture.style.animation {
                case .none: p = 1
                case .fade: p = level
                case .pop: p = 0.65 + 0.35 * pow(fraction, 0.5)
                case .rise: p = 0.65 + 0.35 * pow(fraction, 2)
                }
                let animated = accent.image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(p))])
                image = animated.composited(over: image)
            }
            let translated = image.cropped(to: placed.texture.base.extent).transformed(by: transform)
            result = result.map { translated.composited(over: $0) } ?? translated
        }
        return result
    }

    private struct Composed {
        struct Run { let identity: DynamicCaptionOccurrence; let range: NSRange }
        let text: String
        let runs: [Run]
        init(_ groups: [DynamicCaptionProjectedGroup], characterLimit: Int) throws {
            var text = "", column = 0, runs: [Run] = []
            for group in groups {
                if !text.isEmpty {
                    if column >= characterLimit { text += "\n"; column = 0 }
                    else { text += " "; column += 1 }
                }
                let start = text.utf16.count
                for (i,word) in group.group.text.split(separator: " ").enumerated() {
                    if i > 0 {
                        if column + 1 + word.count > characterLimit { text += "\n"; column = 0 }
                        else { text += " "; column += 1 }
                    } else if column > 0 && column + word.count > characterLimit {
                        text += "\n"; column = 0
                    }
                    // A long CJK/grapheme-safe token may wrap without being
                    // split into timed groups; its entire run stays active.
                    for char in word {
                        if column >= characterLimit { text += "\n"; column = 0 }
                        text.append(char); column += 1
                    }
                }
                runs.append(.init(identity: group.identity, range: NSRange(location: start, length: text.utf16.count-start)))
            }
            guard !text.isEmpty, text.utf8.count <= CaptionBurnPlan.maximumTextUTF8Bytes else { throw DynamicCaptionRenderIssue.layout }
            self.text = text; self.runs = runs
        }
    }

    private struct Layout {
        let width: Int
        let height: Int
        let textRect: CGRect
        let font: CTFont
        let size: CGFloat

        static func make(text: String, style: DynamicCaptionStyle, canvasShort: CGFloat, safe: CGRect) throws -> Self {
            let preferred = max(10, canvasShort * (style.preset == .kinetic ? 0.056 : 0.046) * CGFloat(style.sizePercent)/100)
            let minimum = min(preferred, max(8, canvasShort * 0.018))
            var size = preferred
            for _ in 0..<18 {
                try Task.checkCancellation()
                let name: String
                switch style.preset {
                case .studio: name = "HelveticaNeue-Medium"
                case .kinetic: name = "HelveticaNeue-CondensedBlack"
                case .neon: name = "Menlo-Bold"
                case .editorial: name = "Georgia"
                }
                let font = CTFontCreateWithName(name as CFString, size, nil)
                let padding = ceil(max(4, size * 0.6))
                let textWidth = floor(safe.width - 2*padding)
                let heightLimit = floor(min(safe.height*0.52, size*CGFloat(style.maximumLines)*1.8 + 2*padding))
                let height = Int(ceil(heightLimit)), width = Int(ceil(textWidth+2*padding))
                if textWidth > 0, heightLimit > 2*padding, width > 0, height > 0 {
                    let layout = Self(width: width, height: height,
                                      textRect: CGRect(x: padding, y: padding, width: textWidth, height: heightLimit-2*padding),
                                      font: font, size: size)
                    if let frame = try? layout.frame(text: text, style: style, active: nil),
                       let lines = CTFrameGetLines(frame) as? [CTLine] {
                        let needed = ceil(lines.map { CGFloat(CTLineGetTypographicBounds($0,nil,nil,nil)) }.max() ?? textWidth) + 4
                        let tightWidth = min(textWidth, needed)
                        let tight = Self(width: Int(ceil(tightWidth+2*padding)), height: height,
                                         textRect: CGRect(x: padding,y: padding,width: tightWidth,height: heightLimit-2*padding),
                                         font: font, size: size)
                        if (try? tight.frame(text: text, style: style, active: nil)) != nil { return tight }
                        return layout
                    }
                }
                if size <= minimum { break }
                size = max(minimum, size*0.86)
            }
            throw DynamicCaptionRenderIssue.layout
        }

        private func frame(text: String, style: DynamicCaptionStyle, active: NSRange?) throws -> CTFrame {
            var align = CTTextAlignment.center
            let paragraph = withUnsafePointer(to: &align) { pointer in
                var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: UnsafeRawPointer(pointer))
                return CTParagraphStyleCreate(&setting, 1)
            }
            let attributed = NSMutableAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red:1,green:1,blue:1,alpha:active == nil ? 1 : 0),
                NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph
            ])
            if let active {
                let color = style.activeColor
                let cg = CGColor(red: CGFloat(color.red)/255, green: CGFloat(color.green)/255, blue: CGFloat(color.blue)/255, alpha: 1)
                attributed.addAttributes([NSAttributedString.Key(kCTForegroundColorAttributeName as String): cg,
                                          NSAttributedString.Key(kCTUnderlineStyleAttributeName as String): CTUnderlineStyle.single.rawValue,
                                          NSAttributedString.Key(kCTUnderlineColorAttributeName as String): cg], range: active)
            }
            let setter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: attributed.length), CGPath(rect: textRect, transform: nil), nil)
            let visible = CTFrameGetVisibleStringRange(frame)
            guard visible.location == 0, visible.length == attributed.length,
                  let lines = CTFrameGetLines(frame) as? [CTLine], !lines.isEmpty, lines.count <= style.maximumLines,
                  lines.allSatisfy({ CTLineGetTypographicBounds($0,nil,nil,nil) <= Double(textRect.width+1) }) else { throw DynamicCaptionRenderIssue.layout }
            return frame
        }

        func raster(style: DynamicCaptionStyle, active: NSRange?, text: String) throws -> CGImage {
            let frame = try frame(text: text, style: style, active: active)
            guard let context = makeContext(width: width, height: height) else { throw DynamicCaptionRenderIssue.texture }
            let bounds = CGRect(x: 0,y: 0,width: width,height: height)
            context.clear(bounds)
            // Validate actual ink, not only the number of characters that
            // Core Text reports as visible. Padding reserves underline and
            // fallback glyph space on each side.
            if let lines = CTFrameGetLines(frame) as? [CTLine] {
                var origins = [CGPoint](repeating: .zero, count: lines.count)
                CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
                for (line, origin) in zip(lines,origins) {
                    let ink = CTLineGetImageBounds(line, context).offsetBy(dx: origin.x+textRect.minX, dy: origin.y+textRect.minY)
                    guard ink.isNull || ink.isEmpty || bounds.insetBy(dx: 2,dy: 2).contains(ink) else { throw DynamicCaptionRenderIssue.layout }
                }
            }
            if active == nil {
                let backing: CGColor
                let corner: CGFloat
                switch style.preset {
                case .studio: backing = CGColor(gray: 0.04, alpha: 0.78); corner = size*0.45
                case .kinetic: backing = CGColor(gray: 0.015, alpha: 0.94); corner = size*0.10
                case .neon: backing = CGColor(red: 0.03,green: 0.10,blue: 0.17,alpha: 0.88); corner = size*0.20
                case .editorial: backing = CGColor(red: 0.14,green: 0.07,blue: 0.11,alpha: 0.86); corner = size*0.05
                }
                context.setFillColor(backing)
                context.addPath(CGPath(roundedRect: bounds.insetBy(dx: 1,dy: 1), cornerWidth: corner, cornerHeight: corner, transform: nil))
                context.fillPath()
                if style.preset == .neon || style.preset == .editorial {
                    let color = style.activeColor
                    context.setStrokeColor(CGColor(red: CGFloat(color.red)/255,green: CGFloat(color.green)/255,blue: CGFloat(color.blue)/255,alpha: 1))
                    context.setLineWidth(max(1,size*0.06))
                    if style.preset == .neon { context.stroke(bounds.insetBy(dx: 3,dy: 3)) }
                    else { context.move(to: .init(x: size*0.5,y: 3)); context.addLine(to: .init(x: CGFloat(width)-size*0.5,y: 3)); context.strokePath() }
                }
            }
            context.textMatrix = .identity
            CTFrameDraw(frame, context)
            try Task.checkCancellation()
            guard let image = context.makeImage() else { throw DynamicCaptionRenderIssue.texture }
            return image
        }
    }

    private static func makeContext(width: Int, height: Int) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width*4,
                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
    }

    /// Copy the actual nontransparent accent bounds to independent backing
    /// storage, rather than retaining a crop view into a whole page allocation.
    private static func cropAlpha(_ image: CGImage) throws -> (CGImage, CGRect) {
        guard let buffer = makeContext(width: image.width, height: image.height), let data = buffer.data else { throw DynamicCaptionRenderIssue.texture }
        let full = CGRect(x: 0,y: 0,width: image.width,height: image.height)
        buffer.clear(full)
        buffer.draw(image, in: full)
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var left = image.width, right = -1, top = image.height, bottom = -1
        for y in 0..<image.height {
            if y % 32 == 0 { try Task.checkCancellation() }
            for x in 0..<image.width where bytes[y*buffer.bytesPerRow+x*4+3] != 0 {
                left = min(left,x); right = max(right,x); top = min(top,y); bottom = max(bottom,y)
            }
        }
        guard left <= right, top <= bottom else { throw DynamicCaptionRenderIssue.texture }
        // CGImage cropping addresses top-left rows. CI uses bottom-left.
        let crop = CGRect(x: left,y: top,width: right-left+1,height: bottom-top+1)
        guard let cropped = image.cropping(to: crop), let independent = makeContext(width: cropped.width,height: cropped.height) else { throw DynamicCaptionRenderIssue.texture }
        let local = CGRect(x: 0,y: 0,width: cropped.width,height: cropped.height)
        independent.clear(local)
        independent.draw(cropped, in: local)
        guard let copy = independent.makeImage() else { throw DynamicCaptionRenderIssue.texture }
        return (copy, CGRect(x: left,y: image.height-bottom-1,width: cropped.width,height: cropped.height))
    }
}
