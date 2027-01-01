// SPDX-License-Identifier: MIT
import Foundation

/// Upright top-left normalized source coordinates. No viewport/letterbox
/// coordinates, image bytes, or unbounded stroke storage in the document.
public struct MarkupPoint: Hashable, Sendable {
    public let x, y: Double
    public init?(x: Double,y: Double) {
        guard x.isFinite,y.isFinite,(0...1).contains(x),(0...1).contains(y) else { return nil }
        self.x=x;self.y=y
    }
}

public enum MarkupKind: String, CaseIterable, Sendable { case ink, line, arrow, rectangle, ellipse }
public enum MarkupColor: String, CaseIterable, Sendable { case pink, mint, red, yellow, white, black }

public struct MarkupStroke: Equatable, Sendable {
    public static let maximumPoints=1024
    public let kind: MarkupKind
    public let points: [MarkupPoint]
    public let color: MarkupColor
    public let width: Double // fraction of short image edge
    public init?(kind: MarkupKind, points:[MarkupPoint], color:MarkupColor,width:Double) {
        guard (kind == .ink ? (1...Self.maximumPoints).contains(points.count) : points.count == 2),
              width.isFinite,(0.002...0.065).contains(width) else { return nil }
        if kind != .ink {
            guard points[0] != points[1] else { return nil }
            if kind == .ellipse || kind == .rectangle {
                guard abs(points[0].x-points[1].x)>0.001, abs(points[0].y-points[1].y)>0.001 else { return nil }
            }
        }
        self.kind=kind;self.points=points;self.color=color;self.width=width
    }

    /// Classify only after an explicit hold. Open/freeform curves are kept
    /// as ink. Distances use physical source aspect, not a distorted unit square.
    public func straightened(aspect: Double) -> Self? {
        guard kind == .ink,points.count>=3,aspect.isFinite,(0.01...100).contains(aspect) else { return nil }
        let sx=max(1,aspect),sy=max(1,1/aspect)
        func delta(_ a:MarkupPoint,_ b:MarkupPoint)->Double { hypot((a.x-b.x)*sx,(a.y-b.y)*sy) }
        let start=points[0],end=points[points.count-1]
        let chord=delta(start,end), length=zip(points,points.dropFirst()).reduce(0.0){$0+delta($1.0,$1.1)}
        guard length>0.045 else { return nil }
        if chord>0.04, length < chord*1.14 {
            let dx=(end.x-start.x)*sx,dy=(end.y-start.y)*sy
            var error=0.0
            for point in points {
                let px:Double=(point.x-start.x)*sx
                let py:Double=(point.y-start.y)*sy
                let perpendicular:Double=abs(px*dy-py*dx)/chord
                error=max(error,perpendicular)
            }
            if error<max(0.006,chord*0.045) { return Self(kind:.line,points:[start,end],color:color,width:width) }
        }
        let minX=points.map(\.x).min()!,maxX=points.map(\.x).max()!
        let minY=points.map(\.y).min()!,maxY=points.map(\.y).max()!
        let w=(maxX-minX)*sx,h=(maxY-minY)*sy, diagonal=hypot(w,h)
        guard points.count>=12,w>0.035,h>0.035,chord<diagonal*0.13,
              length>1.8*diagonal, length<3.6*(w+h) else { return nil }
        let cx=(minX+maxX)/2,cy=(minY+maxY)/2
        let normalized:[(Double,Double)]=points.map { p in
            let x=(p.x-cx)*sx/(w/2)
            let y=(p.y-cy)*sy/(h/2)
            return (x,y)
        }
        // Require one coherent turn around the center (not a bow-tie,
        // doubled loop or stroke that doubles back).
        let angles=zip(normalized,normalized.dropFirst()).map { a,b in
            atan2(a.0*b.1-a.1*b.0,a.0*b.0+a.1*b.1)
        }
        let winding=abs(angles.reduce(0,+)), angularTravel=angles.reduce(0){$0+abs($1)}
        guard (5.4...7.2).contains(winding),angularTravel < winding*1.15 else { return nil }
        let ellipseErrors=normalized.map { abs(hypot($0.0,$0.1)-1) }.sorted()
        let boxErrors=normalized.map { abs(max(abs($0.0),abs($0.1))-1) }.sorted()
        // 90th percentile plus four occupied quadrants prevents C-shaped
        // arcs or scribbles from becoming convincing closed figures.
        let q=(points.count-1)*9/10
        let quadrants=Set(normalized.filter { abs($0.0)>0.25 && abs($0.1)>0.25 }.map { ($0.0>0 ? 1:0)+($0.1>0 ? 2:0) })
        guard quadrants.count==4 else { return nil }
        let kind:MarkupKind
        if ellipseErrors[q]<0.16 && ellipseErrors[q]<boxErrors[q] { kind = .ellipse }
        else if boxErrors[q]<0.14 && boxErrors[q]<ellipseErrors[q] { kind = .rectangle }
        else { return nil }
        var a=minX,b=maxX,c=minY,d=maxY
        if (0.8...1.25).contains(w/h) {
            let half=min(w,h)/2
            a=cx-half/sx;b=cx+half/sx;c=cy-half/sy;d=cy+half/sy
        }
        guard let first=MarkupPoint(x:a,y:c),let last=MarkupPoint(x:b,y:d) else { return nil }
        return Self(kind:kind,points:[first,last],color:color,width:width)
    }
}

/// The matte is owned by the session's immutable source file, never by
/// the edit history. A nil style restores the original; other styles share
/// the same inferred foreground and preserve source-space crop and ink.
public enum QuickPhotoCutout: String, CaseIterable, Sendable {
    case transparent, stickerThin, stickerMedium, stickerStrong

    public var outline: Double {
        switch self {
        case .transparent: 0
        case .stickerThin: 0.30
        case .stickerMedium: 0.65
        case .stickerStrong: 1
        }
    }
}

/// The point is in the full upright source, independent of the current
/// viewport and crop. Every recipe identifies its own immutable matte.
public enum QuickPhotoSubject: Hashable, Sendable {
    case all
    case point(MarkupPoint)
}

/// Small read-only ticket for a scan on an immutable source. The UI can
/// continue editing ink and rotation while a crop or matte is being computed.
/// Versions detect even an edit followed by Undo (the visible values match
/// again, but the user's intervention must win over the old scan).
public struct QuickPhotoScanStamp: Equatable, Sendable {
    fileprivate var cropVersion: UInt64 = 0
    fileprivate var cutoutVersion: UInt64 = 0

    public func permitsCrop(from previous: Self) -> Bool { cropVersion == previous.cropVersion }
    public func permitsCutout(from previous: Self) -> Bool { cutoutVersion == previous.cutoutVersion }
    public func permitsSubjectFit(from previous: Self) -> Bool { self == previous }
}

public struct MarkupDocument: Equatable, Sendable {
    public static let maximumStrokes = 128
    /// Only a true ordered prefix of the same accepted base may be shown
    /// over that raster. Repeated identical strokes are separate positions.
    public static func unpaintedSuffix(rendered:[MarkupStroke],current:[MarkupStroke],compatibleBase:Bool)->[MarkupStroke]? {
        guard compatibleBase,current.count<=maximumStrokes,rendered.count<=current.count,
              current.prefix(rendered.count).elementsEqual(rendered) else { return nil }
        return Array(current.dropFirst(rendered.count))
    }
    private static let maximumHistory = 256
    public private(set) var strokes: [MarkupStroke] = []
    public private(set) var crop: UnitRegion?
    public private(set) var quarterTurns = 0
    public private(set) var cutout: QuickPhotoCutout?
    public private(set) var subject: QuickPhotoSubject = .all
    public private(set) var scanStamp = QuickPhotoScanStamp()
    private enum Change: Equatable, Sendable {
        case stroke(MarkupStroke)
        case crop(UnitRegion?, UnitRegion?)
        case rotation(Int, Int)
        case cutout(QuickPhotoCutout?, QuickPhotoSubject, QuickPhotoCutout?, QuickPhotoSubject)
    }
    private var past: [Change] = []
    private var future: [Change] = []
    public init() {}
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }
    public var hasEdits: Bool { !strokes.isEmpty || crop != nil || quarterTurns != 0 || cutout != nil }
    public func sameOutput(as other: Self) -> Bool {
        strokes == other.strokes && crop == other.crop && quarterTurns == other.quarterTurns && cutout == other.cutout && subject == other.subject
    }
    private mutating func advanceScanStamp(for change: Change) {
        switch change {
        case .crop: scanStamp.cropVersion &+= 1
        case .cutout: scanStamp.cutoutVersion &+= 1
        case .stroke, .rotation: break
        }
    }
    private mutating func record(_ change: Change) {
        advanceScanStamp(for: change)
        if past.count == Self.maximumHistory { past.removeFirst() }
        past.append(change); future.removeAll(keepingCapacity: true)
    }
    @discardableResult public mutating func add(_ stroke: MarkupStroke) -> Bool {
        guard strokes.count < Self.maximumStrokes else { return false }
        strokes.append(stroke); record(.stroke(stroke)); return true
    }
    public mutating func setCrop(_ region: UnitRegion?) {
        let next = region == .full ? nil : region
        guard crop != next else { return }
        let before = crop; crop = next; record(.crop(before, next))
    }
    public mutating func setCutout(_ value: QuickPhotoCutout?) {
        setCutout(value, subject: value == nil ? .all : subject)
    }
    public mutating func setCutout(_ value: QuickPhotoCutout?, subject target: QuickPhotoSubject) {
        let next = value == nil ? QuickPhotoSubject.all : target
        guard cutout != value || subject != next else { return }
        let before = cutout, previous = subject
        cutout = value; subject = next
        record(.cutout(before, previous, value, next))
    }
    public mutating func rotate(by turns: Int) {
        let next = (quarterTurns + turns % 4 + 4) % 4
        guard next != quarterTurns else { return }
        let before = quarterTurns; quarterTurns = next; record(.rotation(before, next))
    }
    public mutating func undo() {
        guard let change = past.popLast() else { return }
        switch change {
        case .stroke: _ = strokes.popLast()
        case .crop(let before, _): crop = before
        case .rotation(let before, _): quarterTurns = before
        case .cutout(let before, let target, _, _): cutout = before; subject = target
        }
        advanceScanStamp(for: change)
        future.append(change)
    }
    public mutating func redo() {
        guard let change = future.popLast() else { return }
        switch change {
        case .stroke(let stroke): strokes.append(stroke)
        case .crop(_, let after): crop = after
        case .rotation(_, let after): quarterTurns = after
        case .cutout(_, _, let after, let target): cutout = after; subject = target
        }
        advanceScanStamp(for: change)
        past.append(change)
    }
    public func cropRect(width: Int, height: Int) -> PixelRect? {
        var edit = PhotoEdit()
        if let crop { edit.setUprightFreeCrop(crop) }
        return edit.cropRect(width: width, height: height)
    }
}

/// Crop coordinates remain in the full upright source even when the visible
/// raster, camera zoom or display orientation changes.
public struct MarkupCropGeometry: Equatable, Sendable {
    public let source: EditingSize
    public let rect: PixelRect
    public init?(source: EditingSize, rect: PixelRect) {
        guard rect.x >= 0, rect.y >= 0, rect.width > 0, rect.height > 0,
              rect.x <= source.width, rect.y <= source.height,
              rect.width <= source.width - rect.x, rect.height <= source.height - rect.y else { return nil }
        self.source = source; self.rect = rect
    }
    public var region: UnitRegion? {
        let x=Double(rect.x)/Double(source.width), y=Double(rect.y)/Double(source.height)
        return UnitRegion(x:x,y:y,width:min(1-x,Double(rect.width)/Double(source.width)),
                          height:min(1-y,Double(rect.height)/Double(source.height)))
    }
    public func sourcePoint(x: Double, y: Double) -> MarkupPoint? {
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return MarkupPoint(x: (Double(rect.x) + x * Double(rect.width))/Double(source.width),
                           y: (Double(rect.y) + y * Double(rect.height))/Double(source.height))
    }
}

/// Navigation is separate from edit state. Store normalized pan so changing
/// the display orientation retains perspective without modifying the photo.
public struct MarkupViewport: Equatable, Sendable {
    public private(set) var scale = 1.0
    public private(set) var angle = 0.0
    public private(set) var panX = 0.0
    public private(set) var panY = 0.0
    public init() {}
    public mutating func zoom(by factor: Double) {
        guard factor.isFinite, factor > 0 else { return }
        scale = min(8, max(0.6, scale * factor))
    }
    public mutating func rotate(by radians: Double) {
        guard radians.isFinite else { return }
        angle = (angle + radians).truncatingRemainder(dividingBy: 2 * .pi)
    }
    public mutating func pan(dx: Double, dy: Double) {
        guard dx.isFinite, dy.isFinite else { return }
        panX = max(-0.9, min(0.9, panX + dx)); panY = max(-0.9, min(0.9, panY + dy))
    }
    public mutating func snapCardinal(tolerance: Double = 4 * .pi / 180) {
        let target = (angle / (.pi/2)).rounded() * (.pi/2)
        if abs(angle-target) <= tolerance { angle = target }
    }
    public var snappedQuarterTurns: Int? {
        let target = (angle / (.pi/2)).rounded()
        guard abs(angle - target * (.pi/2)) <= 4 * .pi / 180 else { return nil }
        return (Int(target) % 4 + 4) % 4
    }
    /// Inverse of the centered scale/rotate/translate applied to the photo.
    public func localPoint(screenX: Double, screenY: Double, viewportWidth: Double, viewportHeight: Double,
                           imageWidth: Double, imageHeight: Double, contentTurns: Int = 0) -> MarkupPoint? {
        guard [screenX,screenY,viewportWidth,viewportHeight,imageWidth,imageHeight].allSatisfy(\.isFinite),
              viewportWidth > 0, viewportHeight > 0, imageWidth > 0, imageHeight > 0 else { return nil }
        let dx = screenX - viewportWidth * (0.5 + panX), dy = screenY - viewportHeight * (0.5 + panY)
        let radians = angle + Double(contentTurns % 4) * .pi/2
        let c = cos(radians), s = sin(radians)
        return MarkupPoint(x: (dx*c+dy*s)/scale/imageWidth+0.5,
                           y: (-dx*s+dy*c)/scale/imageHeight+0.5)
    }
}
