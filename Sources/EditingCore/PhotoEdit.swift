// SPDX-License-Identifier: MIT

public enum PhotoLook: String, CaseIterable, Identifiable, Sendable {
    case original = "Original", film = "Film 35", chrome = "Chrome", amber = "Amber"
    case arctic = "Arctic", noir = "Noir", fade = "Fade", punch = "Punch"
    case bloom = "Bloom", comic = "Comic"
    case pineMist = "Pine Mist", silverRain = "Silver Rain"
    case blueHour = "Blue Hour", amberDusk = "Amber Dusk"
    case moonshade = "Moonshade", cedarHaze = "Cedar Haze"

    public var cinematic: CinematicLook? { CinematicLook(rawValue: rawValue) }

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
    case original = "Original", free = "Free", square = "1:1", portrait = "4:5", story = "9:16", wide = "16:9"

    public var id: Self { self }
    public var title: String { rawValue }
    public var aspect: Double? {
        switch self {
        case .original, .free: nil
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
    /// 0 is the original background; 0.5 reproduces the previous fixed blur.
    public var backdropBlur = 0.5
    public var outline = 0.0
    public var edge = 0.0
    public var crop: PhotoCrop = .original
    /// Free rectangle on the canonical upright original. Quantize once in
    /// that raster, then rotate/mirror integer edges for exact orientation.
    public var freeCrop: UnitRegion?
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
        edit.backdropBlur = limit(backdropBlur, 0...1, fallback: 0.5)
        edit.outline = limit(outline, 0...1)
        edit.edge = limit(edge, -1...1)
        edit.zoom = limit(zoom, 1...4, fallback: 1)
        edit.offsetX = limit(offsetX, -1...1)
        edit.offsetY = limit(offsetY, -1...1)
        edit.quarterTurns = (quarterTurns % 4 + 4) % 4
        if edit.crop != .free { edit.freeCrop = nil }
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

    public enum CropHandle: CaseIterable, Equatable, Sendable {
        case topLeft, topRight, bottomLeft, bottomRight, move
    }

    /// The frame is stored relative to the fully oriented source, not a
    /// downsampled or previously cropped preview. A resize pins the opposite
    /// corner, while translating preserves both dimensions.
    public func cropRegion(width: Int, height: Int) -> UnitRegion? {
        guard let (w, h, r) = geometry(width, height) else { return nil }
        if crop == .free, let freeCrop { return oriented(freeCrop) }
        let x = Double(r.x) / Double(w), y = Double(r.y) / Double(h)
        let right = Double(r.x + r.width) / Double(w), bottom = Double(r.y + r.height) / Double(h)
        return UnitRegion(x: x, y: y, width: right - x, height: bottom - y)
    }

    public mutating func adjustCrop(_ handle: CropHandle, dx: Double, dy: Double,
                                    width: Int, height: Int) {
        guard dx.isFinite, dy.isFinite, let (w, h, _) = geometry(width, height),
              let region = cropRegion(width: width, height: height) else { return }
        guard dx != 0 || dy != 0 else { return }
        var l = region.x, t = region.y
        var r = region.x + region.width, b = region.y + region.height
        // At least one real preview pixel; keep opposite boundaries fixed.
        let minW = min(region.width, 1 / Double(w))
        let minH = min(region.height, 1 / Double(h))
        switch handle {
        case .move:
            let x = min(1 - r, max(-l, dx)), y = min(1 - b, max(-t, dy))
            l += x; r += x; t += y; b += y
        case .topLeft:
            l = min(r - minW, max(0, l + dx)); t = min(b - minH, max(0, t + dy))
        case .topRight:
            r = max(l + minW, min(1, r + dx)); t = min(b - minH, max(0, t + dy))
        case .bottomLeft:
            l = min(r - minW, max(0, l + dx)); b = max(t + minH, min(1, b + dy))
        case .bottomRight:
            r = max(l + minW, min(1, r + dx)); b = max(t + minH, min(1, b + dy))
        }
        // Avoid losing a previously legal edge to floating point addition.
        l = max(0, min(1, l)); t = max(0, min(1, t))
        r = max(l, min(1, r)); b = max(t, min(1, b))
        guard let next = UnitRegion(x: l, y: t, width: r - l, height: b - t),
              next != region else { return }
        setFreeCrop(displayRegion: next)
    }

    public struct CropContactDelta: Equatable, Sendable {
        public let handle: CropHandle
        public let dx: Double
        public let dy: Double
        public init(handle: CropHandle, dx: Double, dy: Double) {
            self.handle = handle; self.dx = dx; self.dy = dy
        }
    }

    /// Simultaneous corner input is evaluated once from the same oriented
    /// baseline. Contacts on a shared edge contribute their average; the
    /// rectangle never crosses, flips, or shrinks below one source pixel.
    public mutating func adjustCrop(contacts: [CropContactDelta], width: Int, height: Int) {
        guard !contacts.isEmpty, contacts.count <= 4,
              contacts.allSatisfy({ $0.dx.isFinite && $0.dy.isFinite }),
              CropHandle.allCases.allSatisfy({ handle in contacts.filter { $0.handle == handle }.count <= 1 }),
              contacts.contains(where: { $0.dx != 0 || $0.dy != 0 }),
              let (w, h, _) = geometry(width, height),
              let region = cropRegion(width: width, height: height) else { return }
        if contacts.count == 1, let contact = contacts.first {
            adjustCrop(contact.handle, dx: contact.dx, dy: contact.dy, width: width, height: height)
            return
        }
        guard !contacts.contains(where: { $0.handle == .move }) else { return }
        // Canonical corner order prevents contact-delivery order from
        // changing floating-point sums or the resulting source rectangle.
        let ordered = CropHandle.allCases.compactMap { handle in contacts.first { $0.handle == handle } }
        func mean(_ handles: [CropHandle], horizontal: Bool) -> Double? {
            let values = ordered.filter { handles.contains($0.handle) }.map { horizontal ? $0.dx : $0.dy }
            guard !values.isEmpty else { return nil }
            return values.reduce(0) { $0 + $1 / Double(values.count) }
        }
        func axis(_ lo: Double, _ hi: Double, _ lowDelta: Double?, _ highDelta: Double?, pixels: Int) -> (Double, Double) {
            let minimum = min(hi - lo, 1 / Double(pixels))
            switch (lowDelta, highDelta) {
            case (nil, nil): return (lo, hi)
            case (let d?, nil): return (min(hi - minimum, max(0, lo + d)), hi)
            case (nil, let d?): return (lo, max(lo + minimum, min(1, hi + d)))
            case (let a?, let b?):
                let l = min(1, max(0, lo + a)), r = min(1, max(0, hi + b))
                if r - l >= minimum { return (l, r) }
                let center = min(1 - minimum / 2, max(minimum / 2, (l + r) / 2))
                return (max(0, center - minimum / 2), min(1, center + minimum / 2))
            }
        }
        let x = axis(region.x, region.x + region.width,
                     mean([.topLeft, .bottomLeft], horizontal: true),
                     mean([.topRight, .bottomRight], horizontal: true), pixels: w)
        let y = axis(region.y, region.y + region.height,
                     mean([.topLeft, .topRight], horizontal: false),
                     mean([.bottomLeft, .bottomRight], horizontal: false), pixels: h)
        guard let next = UnitRegion(x: x.0, y: y.0, width: x.1 - x.0, height: y.1 - y.0),
              next != region else { return }
        setFreeCrop(displayRegion: next)
    }

    /// Snap only actively dragged boundaries near a verified upright matte
    /// edge or original image boundary. Distance is a display-space budget
    /// supplied by the caller, independent of source pixel density.
    public mutating func snapCrop(contacts: [CropContactDelta], width: Int, height: Int,
                                  detected: UnitRegion?, toleranceX: Double, toleranceY: Double) {
        guard !contacts.isEmpty, contacts.count <= 4,
              contacts.allSatisfy({ $0.dx.isFinite && $0.dy.isFinite }),
              CropHandle.allCases.allSatisfy({ handle in contacts.filter { $0.handle == handle }.count <= 1 }),
              !contacts.contains(where: { $0.handle == .move }),
              let (w,h,_) = geometry(width,height),
              let region=cropRegion(width:width,height:height),
              toleranceX.isFinite,toleranceY.isFinite,toleranceX>=0,toleranceY>=0 else {return}
        let target=detected.map(oriented)
        func moved(_ handles: [CropHandle], horizontal: Bool) -> Bool {
            // Match adjustCrop's shared-edge average in canonical order.
            // Equal opposing fingers must not magnetize a stationary edge.
            let values = handles.compactMap { handle in contacts.first { $0.handle == handle } }
                .map { horizontal ? $0.dx : $0.dy }
            guard !values.isEmpty else { return false }
            return values.reduce(0) { $0 + $1 / Double(values.count) } != 0
        }
        func snap(_ value:Double,_ targets:[Double],_ tolerance:Double,_ active:Bool)->Double {
            guard active,let nearest=targets.min(by:{abs($0-value)<abs($1-value)}),
                  abs(nearest-value)<=min(0.04,tolerance) else {return value}
            return nearest
        }
        let left=region.x, right=left+region.width, top=region.y,bottom=top+region.height
        var l=snap(left,[0,target?.x ?? 0],toleranceX,moved([.topLeft,.bottomLeft],horizontal:true))
        var r=snap(right,[1,target.map{$0.x+$0.width} ?? 1],toleranceX,moved([.topRight,.bottomRight],horizontal:true))
        var t=snap(top,[0,target?.y ?? 0],toleranceY,moved([.topLeft,.topRight],horizontal:false))
        var b=snap(bottom,[1,target.map{$0.y+$0.height} ?? 1],toleranceY,moved([.bottomLeft,.bottomRight],horizontal:false))
        // Two opposing contacts may both approach one guide. Never cross or
        // narrow the existing legal selection below one real source pixel.
        if r-l < min(region.width,1/Double(w)) {l=left;r=right}
        if b-t < min(region.height,1/Double(h)) {t=top;b=bottom}
        if let next=UnitRegion(x:l,y:t,width:r-l,height:b-t),next != region {setFreeCrop(displayRegion:next)}
    }

    /// A detector measures the upright original, not the current crop or
    /// display orientation. Preserve that exact source rectangle through
    /// every rotation/mirror without applying the inverse transform twice.
    public mutating func setUprightFreeCrop(_ region: UnitRegion) {
        crop = .free; freeCrop = region; zoom = 1; offsetX = 0; offsetY = 0
    }

    public mutating func setFreeCrop(displayRegion: UnitRegion) {
        var region = displayRegion
        if mirrored { region = Self.mirror(region) }
        for _ in 0..<((4 - normalized.quarterTurns) % 4) { region = Self.turn(region) }
        crop = .free; freeCrop = region; zoom = 1; offsetX = 0; offsetY = 0
    }

    private static func safeRegion(x: Double, y: Double, width: Double, height: Double, fallback: UnitRegion) -> UnitRegion {
        UnitRegion(x: min(1 - width, max(0, x)), y: min(1 - height, max(0, y)),
                   width: width, height: height) ?? fallback
    }
    private static func turn(_ r: UnitRegion) -> UnitRegion {
        safeRegion(x: 1 - r.y - r.height, y: r.x, width: r.height, height: r.width, fallback: r)
    }
    private static func mirror(_ r: UnitRegion) -> UnitRegion {
        safeRegion(x: 1 - r.x - r.width, y: r.y, width: r.width, height: r.height, fallback: r)
    }
    private func oriented(_ source: UnitRegion) -> UnitRegion {
        var r = source
        for _ in 0..<normalized.quarterTurns { r = Self.turn(r) }
        if mirrored { r = Self.mirror(r) }
        return r
    }

    /// Preserve the same selected source content across an oriented 90°
    /// display rotation and mirror, including asymmetric free rectangles.
    public mutating func rotateCropClockwise() {
        let delta = mirrored ? -1 : 1
        quarterTurns = (normalized.quarterTurns + delta + 4) % 4
        let oldX = offsetX; offsetX = -offsetY; offsetY = oldX
    }

    public mutating func flipCropHorizontally() {
        mirrored.toggle(); offsetX.negate()
    }

    private func geometry(_ width: Int, _ height: Int) -> (w: Int, h: Int, rect: PixelRect)? {
        guard min(width, height) > 0, max(width, height) <= Int32.max else { return nil }
        let edit = normalized
        let (w, h) = edit.quarterTurns.isMultiple(of: 2) ? (width, height) : (height, width)
        if edit.crop == .free, let region = edit.freeCrop {
            let left = min(width - 1, max(0, Int((region.x * Double(width)).rounded())))
            let top = min(height - 1, max(0, Int((region.y * Double(height)).rounded())))
            let right = max(left + 1, min(width, Int(((region.x + region.width) * Double(width)).rounded())))
            let bottom = max(top + 1, min(height, Int(((region.y + region.height) * Double(height)).rounded())))
            var r = PixelRect(x: left, y: top, width: right - left, height: bottom - top)
            var sw = width, sh = height
            for _ in 0..<edit.quarterTurns {
                r = PixelRect(x: sh - r.y - r.height, y: r.x, width: r.height, height: r.width)
                (sw, sh) = (sh, sw)
            }
            if edit.mirrored { r = PixelRect(x: sw - r.x - r.width, y: r.y, width: r.width, height: r.height) }
            return (w, h, r)
        }
        let aspect = edit.crop.aspect ?? (Double(w) / Double(h))
        let cw = max(1, Int((min(Double(w), Double(h) * aspect) / edit.zoom).rounded()))
        let ch = max(1, Int((min(Double(h), Double(w) / aspect) / edit.zoom).rounded()))
        let left = Int((Double(w - cw) * (1 + edit.offsetX) / 2).rounded())
        let top = Int((Double(h - ch) * (1 + edit.offsetY) / 2).rounded())
        return (w, h, PixelRect(x: left, y: top, width: cw, height: ch))
    }
}
