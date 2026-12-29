import Foundation

/// Half-open pixel bounds in upright source coordinates, measured from the top left.
public struct PixelRect: Equatable, Codable, Sendable {
    public let x, y, width, height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public enum SmartCropReason: String, Sendable {
    case detected, noReliableBorder, invalidInput
}

public struct SmartCropResult: Equatable, Sendable {
    public let sourceWidth, sourceHeight: Int
    /// Invalid data returns nil. For a valid but uncertain image, this is the full frame.
    public let rect: PixelRect?
    /// Geometric evidence score, not a calibrated probability.
    public let confidence: Double
    public let reason: SmartCropReason
    public var didCrop: Bool { reason == .detected }
}

public enum SmartCrop {
    private enum Tone: Equatable, Sendable { case black, white, clear, color(UInt8, UInt8, UInt8) }
    private struct Band: Sendable {
        let depth: Int
        let strength: Double
        static let none = Band(depth: 0, strength: 0)
    }

    /// Detects near-black, near-white or transparent straight borders. Optional
    /// uniform colored mattes require stronger contrast and explicit review.
    /// Input must already be in display orientation and RGBA byte order. Padding is ignored.
    /// Intended for snap-to-edge suggestions; the caller must keep the original asset.
    public static func detect(rgba: [UInt8], width: Int, height: Int, bytesPerRow: Int? = nil, allowColoredBorders: Bool = false) -> SmartCropResult {
        guard width > 0, height > 0, width <= Int.max / 4 else {
            return invalid(width, height)
        }
        let rowLength = width * 4
        let stride = bytesPerRow ?? rowLength
        // The last physical row need not include its padding. Division avoids overflowing a
        // height*stride product when the caller provides corrupt metadata.
        guard stride >= rowLength, rgba.count >= rowLength,
              height - 1 <= (rgba.count - rowLength) / stride else {
            return invalid(width, height)
        }
        let full = PixelRect(x: 0, y: 0, width: width, height: height)
        let unchanged = SmartCropResult(sourceWidth: width, sourceHeight: height, rect: full,
                                        confidence: 0, reason: .noReliableBorder)
        guard min(width, height) >= 4 else { return unchanged }

        @inline(__always) func seedTone(_ i: Int) -> Tone? {
            let alpha = rgba[i + 3]
            if alpha <= 4 { return .clear }
            guard alpha >= 251 else { return nil }
            let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
            if max(r, max(g,b)) <= 10 { return .black }
            if min(r, min(g,b)) >= 245 { return .white }
            return allowColoredBorders ? .color(r,g,b) : nil
        }

        // 0 = credible border, 1 = slight compression deviation, 2 = not safe to discard.
        @inline(__always) func match(_ i: Int, _ tone: Tone) -> Int {
            let alpha = rgba[i + 3]
            switch tone {
            case .clear: return alpha <= 4 ? 0 : (alpha <= 12 ? 1 : 2)
            case .black, .white:
                guard alpha >= 250 else { return 2 }
                let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
                let distance = tone == .black ? max(r, max(g,b)) : 255 - min(r, min(g,b))
                return distance <= 10 ? 0 : (distance <= 24 ? 1 : 2)
            case let .color(r, g, b):
                guard alpha >= 250 else { return 2 }
                let distance = max(abs(Int(rgba[i])-Int(r)), max(abs(Int(rgba[i+1])-Int(g)), abs(Int(rgba[i+2])-Int(b))))
                return distance <= 8 ? 0 : (distance <= 18 ? 1 : 2)
            }
        }

        @inline(__always) func strongChange(_ i: Int, from tone: Tone) -> Bool {
            let alpha = rgba[i + 3]
            if tone == .clear { return alpha >= 128 }
            if alpha <= 12 { return true }
            guard alpha >= 128 else { return false }
            let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
            if case let .color(red, green, blue) = tone {
                return max(abs(Int(r)-Int(red)), max(abs(Int(g)-Int(green)), abs(Int(b)-Int(blue)))) >= 54
            }
            return tone == .black ? max(r, max(g,b)) >= 54 : min(r, min(g,b)) <= 201
        }

        // offset indexes only already-validated coordinates. We never discard lines on the
        // strength of a few sparse samples: every pixel on a proposed border is checked.
        func band(axisLength: Int, span: Int, offset: (Int, Int) -> Int) -> Band {
            guard span >= 4 else { return .none }
            let boundary = offset(0, span / 2)
            guard let tone = seedTone(boundary) ?? seedTone(offset(0, span / 4))
                    ?? seedTone(offset(0, span - 1 - span / 4)) else { return .none }
            let cap = max(1, (axisLength / 5) * 2 + (axisLength % 5) * 2 / 5)
            let permittedSoftPixels = span / 128
            func isBorder(_ line: Int) -> Bool {
                var soft = 0
                for pos in 0..<span {
                    switch match(offset(line, pos), tone) {
                    case 0: break
                    case 1:
                        soft += 1
                        if soft > permittedSoftPixels { return false }
                    default: return false
                    }
                }
                return true
            }
            var depth = 0
            while depth <= cap && depth < axisLength && isBorder(depth) { depth += 1 }
            guard depth > 0, depth <= cap, depth < axisLength else { return .none }
            var changed = 0
            for pos in 0..<span where strongChange(offset(depth, pos), from: tone) { changed += 1 }
            let strength = Double(changed) / Double(span)
            // A slow fade or one bright HUD pixel isn't a hard matte/content boundary.
            let required: Double
            if case .color = tone { required = 0.75 } else { required = 0.30 }
            guard strength >= required else { return .none }
            return Band(depth: depth, strength: strength)
        }

        let top = band(axisLength: height, span: width) { line, pos in line * stride + pos * 4 }
        let bottom = band(axisLength: height, span: width) { line, pos in (height - 1 - line) * stride + pos * 4 }
        let remainingHeight = height - top.depth - bottom.depth
        let left = band(axisLength: width, span: remainingHeight) { line, pos in (top.depth + pos) * stride + line * 4 }
        let right = band(axisLength: width, span: remainingHeight) { line, pos in (top.depth + pos) * stride + (width - 1 - line) * 4 }
        let cropped = PixelRect(x: left.depth, y: top.depth, width: width - left.depth - right.depth, height: remainingHeight)
        guard cropped != full, min(cropped.width, cropped.height) >= 2 else { return unchanged }
        let minContrast = [top,bottom,left,right].filter { $0.depth > 0 }.map { $0.strength }.min() ?? 0
        return SmartCropResult(sourceWidth: width, sourceHeight: height, rect: cropped,
                               confidence: 0.55 + 0.40 * minContrast, reason: .detected)
    }

    /// Returns only edges that can be removed in *all* sampled frames. Never intersect
    /// content boxes: that would cut content out of frames with smaller matte borders.
    /// The caller must sample scene changes as well as regular intervals. Unsampled frames
    /// can always contain new content; offer this as a preview, not a destructive edit.
    public static func consensus(_ frames: [SmartCropResult]) -> SmartCropResult {
        guard let first = frames.first else { return invalid(0, 0) }
        let w = first.sourceWidth, h = first.sourceHeight
        guard let initial = first.rect, w > 0, h > 0 else { return invalid(w, h) }
        var x = initial.x, y = initial.y
        var maxX = initial.x + initial.width, maxY = initial.y + initial.height
        var confidence = first.confidence
        for frame in frames {
            guard frame.sourceWidth == w, frame.sourceHeight == h, let rect = frame.rect else { return invalid(w, h) }
            x = min(x, rect.x); y = min(y, rect.y)
            maxX = max(maxX, rect.x + rect.width); maxY = max(maxY, rect.y + rect.height)
            confidence = min(confidence, frame.confidence)
        }
        let full = PixelRect(x: 0, y: 0, width: w, height: h)
        let union = PixelRect(x: x, y: y, width: maxX - x, height: maxY - y)
        guard frames.count >= 3, union != full else {
            return SmartCropResult(sourceWidth: w, sourceHeight: h, rect: full, confidence: 0, reason: .noReliableBorder)
        }
        return SmartCropResult(sourceWidth: w, sourceHeight: h, rect: union, confidence: confidence, reason: .detected)
    }

    private static func invalid(_ width: Int, _ height: Int) -> SmartCropResult {
        SmartCropResult(sourceWidth: width, sourceHeight: height, rect: nil, confidence: 0, reason: .invalidInput)
    }
}
