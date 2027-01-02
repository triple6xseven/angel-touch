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
        func band(axisLength: Int, span: Int, contiguous: Bool = false, offset: (Int, Int) -> Int) -> Band {
            guard span >= 4 else { return .none }
            let boundary = offset(0, span / 2)
            guard let tone = seedTone(boundary) ?? seedTone(offset(0, span / 4))
                    ?? seedTone(offset(0, span - 1 - span / 4)) else { return .none }
            let cap = max(1, (axisLength / 5) * 2 + (axisLength % 5) * 2 / 5)
            let permittedSoftPixels = span / 128
            // Only reuse a fully verified adjacent line if every byte matches.
            // Horizontal rows are contiguous even with padding between rows.
            // No sampled acceptance: non-identical lines take the full validator.
            func isBorder(_ line: Int, softBudget: Int) -> Bool {
                if contiguous, line > 0 {
                    let current = offset(line, 0), previous = offset(line-1, 0)
                    let identical = rgba.withUnsafeBytes { bytes in
                        guard let base = bytes.baseAddress else { return false }
                        return memcmp(base.advanced(by: current), base.advanced(by: previous), span * 4) == 0
                    }
                    if identical { return true }
                }
                // A hard outlier can reject a row immediately. Soft samples
                // still require the exact whole-line budget below.
                if match(offset(line,span/2),tone) == 2 ||
                    match(offset(line,span/4),tone) == 2 ||
                    match(offset(line,span-1-span/4),tone) == 2 { return false }
                var soft = 0
                for pos in 0..<span {
                    switch match(offset(line, pos), tone) {
                    case 0: break
                    case 1:
                        soft += 1
                        if soft > softBudget { return false }
                    default: return false
                    }
                }
                return true
            }
            func extent(softBudget: Int) -> Int {
                var depth = 0
                while depth <= cap && depth < axisLength && isBorder(depth, softBudget: softBudget) { depth += 1 }
                return depth
            }
            let depth = extent(softBudget: permittedSoftPixels)
            if depth > 0, depth <= cap, depth < axisLength {
                var changed = 0
                for pos in 0..<span where strongChange(offset(depth, pos), from: tone) { changed += 1 }
                let strength = Double(changed) / Double(span)
                // A slow fade or one bright HUD pixel isn't a hard matte/content boundary.
                let required: Double
                if case .color = tone { required = 0.75 } else { required = 0.30 }
                if strength >= required { return Band(depth: depth, strength: strength) }
            }
            // Thick neutral screenshot mattes can border a dim photo whose
            // actual transition is broad but never reaches the high-contrast
            // threshold. Admit only bounded soft JPEG deviations, never a
            // single hard pixel, and demand a sharp persistent broad change
            // in the first few *retained* rows. Do not chase a later boundary.
            guard tone == .black || tone == .white else { return .none }
            let relaxed = extent(softBudget: max(permittedSoftPixels, span / 25))
            guard relaxed >= max(8, axisLength / 20), relaxed <= cap,
                  relaxed + 3 < axisLength else { return .none }
            // The interior of a genuine neutral matte must be nearly pure,
            // not merely a dark or pale part of the photograph. Inspect
            // complete interior lines, not sparse acceptance samples.
            for line in [relaxed / 4, relaxed / 2, relaxed * 3 / 4] {
                var pure = 0
                for pos in 0..<span {
                    let i = offset(line, pos)
                    let r=rgba[i], g=rgba[i+1], b=rgba[i+2]
                    if tone == .black ? max(r,max(g,b)) <= 4 : min(r,min(g,b)) >= 251 { pure += 1 }
                }
                guard Double(pure) / Double(span) >= 0.96 else { return .none }
            }
            func hardCount(_ row: Int) -> Int {
                (0..<span).reduce(0) { count, pos in count + (match(offset(row, pos), tone) == 2 ? 1 : 0) }
            }
            guard hardCount(relaxed) >= max(1, span / 32) else { return .none }
            let persistent = (1...3).map { Double(hardCount(relaxed + $0)) / Double(span) }.min() ?? 0
            guard persistent >= 0.60 else { return .none }
            return Band(depth: relaxed, strength: persistent * 0.8)

        }

        // A nested matte can have different colors at the corners. The
        // earlier horizontal-first pass could see vertical strips but never
        // revisit the now-visible horizontal ones. Evaluate both legal
        // removal orders, reusing full-edge scans when no crop changes a span.
        func horizontal(left: Int, right: Int) -> (Band, Band) {
            let span = width - left - right
            return (
                band(axisLength: height, span: span, contiguous: true) { line, pos in line * stride + (left + pos) * 4 },
                band(axisLength: height, span: span, contiguous: true) { line, pos in (height - 1 - line) * stride + (left + pos) * 4 }
            )
        }
        func vertical(top: Int, bottom: Int) -> (Band, Band) {
            let span = height - top - bottom
            return (
                band(axisLength: width, span: span) { line, pos in (top + pos) * stride + line * 4 },
                band(axisLength: width, span: span) { line, pos in (top + pos) * stride + (width - 1 - line) * 4 }
            )
        }
        struct Candidate {
            let top, bottom, left, right: Band
            var minimumStrength: Double {
                [top,bottom,left,right].filter { $0.depth > 0 }.map { $0.strength }.min() ?? 0
            }
            func contains(_ other: Candidate) -> Bool {
                top.depth <= other.top.depth && bottom.depth <= other.bottom.depth &&
                    left.depth <= other.left.depth && right.depth <= other.right.depth
            }
        }
        let (top, bottom) = horizontal(left: 0, right: 0)
        let (left, right) = vertical(top: 0, bottom: 0)
        let (innerLeft, innerRight) = top.depth == 0 && bottom.depth == 0
            ? (left, right) : vertical(top: top.depth, bottom: bottom.depth)
        let (innerTop, innerBottom) = left.depth == 0 && right.depth == 0
            ? (top, bottom) : horizontal(left: left.depth, right: right.depth)
        let rowsFirst = Candidate(top: top, bottom: bottom, left: innerLeft, right: innerRight)
        let columnsFirst = Candidate(top: innerTop, bottom: innerBottom, left: left, right: right)

        // If one independently verified result is contained in the other,
        // select that complete proof. Otherwise keep the union of both
        // retained content rectangles; never combine aggressive edge maxima
        // from two incompatible scans, which could discard unverified pixels.
        let chosen: Candidate
        if rowsFirst.contains(columnsFirst) && columnsFirst.contains(rowsFirst) {
            // Same geometry; retain the more conservative evidence score.
            chosen = rowsFirst.minimumStrength <= columnsFirst.minimumStrength ? rowsFirst : columnsFirst
        } else if rowsFirst.contains(columnsFirst) {
            chosen = columnsFirst
        } else if columnsFirst.contains(rowsFirst) {
            chosen = rowsFirst
        } else {
            func keep(_ a: Band, _ b: Band) -> Band {
                let depth = min(a.depth,b.depth)
                return depth == 0 ? .none : Band(depth: depth, strength: min(a.strength,b.strength))
            }
            chosen = Candidate(top: keep(rowsFirst.top,columnsFirst.top),bottom: keep(rowsFirst.bottom,columnsFirst.bottom),
                               left: keep(rowsFirst.left,columnsFirst.left),right: keep(rowsFirst.right,columnsFirst.right))
        }
        let cropped = PixelRect(x: chosen.left.depth, y: chosen.top.depth,
                                width: width - chosen.left.depth - chosen.right.depth,
                                height: height - chosen.top.depth - chosen.bottom.depth)
        guard cropped != full, min(cropped.width, cropped.height) >= 2 else { return unchanged }
        return SmartCropResult(sourceWidth: width, sourceHeight: height, rect: cropped,
                               confidence: 0.55 + 0.40 * chosen.minimumStrength, reason: .detected)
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
