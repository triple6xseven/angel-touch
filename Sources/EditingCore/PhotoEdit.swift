// SPDX-License-Identifier: MIT

public enum PhotoLook: String, CaseIterable, Identifiable, Sendable {
    case original = "Original", film = "Film 35", chrome = "Chrome", amber = "Amber"
    case arctic = "Arctic", noir = "Noir", fade = "Fade", punch = "Punch"
    case bloom = "Bloom", comic = "Comic"

    public var id: Self { self }
    public var title: String { rawValue }
}

public enum PhotoBackdrop: String, CaseIterable, Identifiable, Sendable {
    case clear = "Clear", blur = "Blur", white = "White"
    case charcoal = "Charcoal", sky = "Sky", peach = "Peach"

    public var id: Self { self }
    public var title: String { rawValue }
}

public enum PhotoCrop: String, CaseIterable, Identifiable, Sendable {
    case original = "Original", square = "1:1", portrait = "4:5", story = "9:16", wide = "16:9"

    public var id: Self { self }
    public var title: String { rawValue }
    public var aspect: Double? {
        switch self {
        case .original: nil
        case .square: 1
        case .portrait: 4.0 / 5
        case .story: 9.0 / 16
        case .wide: 16.0 / 9
        }
    }
}

/// A lightweight snapshot. Source pixels and the selected Vision mask remain
/// separate, so changing a look or reframing never resamples a previous edit.
public struct PhotoEdit: Equatable, Sendable {
    public var look: PhotoLook = .original
    public var intensity = 1.0
    public var exposure = 0.0
    public var contrast = 0.0
    public var saturation = 0.0
    public var warmth = 0.0
    public var vignette = 0.0
    public var backdrop: PhotoBackdrop = .clear
    public var outline = 0.0
    public var edge = 0.0
    public var crop: PhotoCrop = .original
    public var zoom = 1.0
    /// -1 aligns the crop to the leading/top edge, +1 to the trailing/bottom.
    public var offsetX = 0.0
    public var offsetY = 0.0
    public var quarterTurns = 0
    public var mirrored = false

    public init() {}

    public var normalized: PhotoEdit {
        func limit(_ value: Double, _ range: ClosedRange<Double>, fallback: Double = 0) -> Double {
            value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
        }
        var edit = self
        edit.intensity = limit(intensity, 0...1, fallback: 1)
        edit.exposure = limit(exposure, -2...2)
        edit.contrast = limit(contrast, -1...1)
        edit.saturation = limit(saturation, -1...1)
        edit.warmth = limit(warmth, -1...1)
        edit.vignette = limit(vignette, 0...1)
        edit.outline = limit(outline, 0...1)
        edit.edge = limit(edge, -1...1)
        edit.zoom = limit(zoom, 1...4, fallback: 1)
        edit.offsetX = limit(offsetX, -1...1)
        edit.offsetY = limit(offsetY, -1...1)
        edit.quarterTurns = (quarterTurns % 4 + 4) % 4
        return edit
    }

    /// Input dimensions always refer to the upright, EXIF-corrected source.
    /// Rotate clockwise, then mirror horizontally, then crop in display space.
    public func cropRect(width: Int, height: Int) -> PixelRect? {
        geometry(width, height)?.rect
    }

    /// Invert the exact rendered crop for a tap inside the displayed photo.
    /// Both coordinate systems are normalized and have their origin at top left.
    public func sourcePoint(x: Double, y: Double, width: Int, height: Int) -> (x: Double, y: Double)? {
        guard (0...1).contains(x), (0...1).contains(y),
              let (w, h, rect) = geometry(width, height) else { return nil }
        let u = (Double(rect.x) + x * Double(rect.width)) / Double(w)
        let v = (Double(rect.y) + y * Double(rect.height)) / Double(h)
        let a = mirrored ? 1 - u : u
        switch normalized.quarterTurns {
        case 1: return (v, 1 - a)
        case 2: return (1 - a, 1 - v)
        case 3: return (1 - v, a)
        default: return (a, v)
        }
    }

    /// Drag the picture under a fixed frame. Deltas are fractions of the
    /// displayed crop's size. Keep subpixel movement until the next render.
    public mutating func pan(x: Double, y: Double, width: Int, height: Int) {
        guard x.isFinite, y.isFinite, let (w, h, rect) = geometry(width, height) else { return }
        let start = normalized
        if w > rect.width {
            offsetX = min(1, max(-1, start.offsetX - 2 * x * Double(rect.width) / Double(w - rect.width)))
        }
        if h > rect.height {
            offsetY = min(1, max(-1, start.offsetY - 2 * y * Double(rect.height) / Double(h - rect.height)))
        }
    }

    private func geometry(_ width: Int, _ height: Int) -> (w: Int, h: Int, rect: PixelRect)? {
        guard min(width, height) > 0, max(width, height) <= Int32.max else { return nil }
        let edit = normalized
        let (w, h) = edit.quarterTurns.isMultiple(of: 2) ? (width, height) : (height, width)
        let aspect = edit.crop.aspect ?? (Double(w) / Double(h))
        let cw = max(1, Int((min(Double(w), Double(h) * aspect) / edit.zoom).rounded()))
        let ch = max(1, Int((min(Double(h), Double(w) / aspect) / edit.zoom).rounded()))
        let left = Int((Double(w - cw) * (1 + edit.offsetX) / 2).rounded())
        let top = Int((Double(h - ch) * (1 + edit.offsetY) / 2).rounded())
        return (w, h, PixelRect(x: left, y: top, width: cw, height: ch))
    }
}
