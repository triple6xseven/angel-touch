// SPDX-License-Identifier: MIT
import Foundation

/// Upright top-left normalized source coordinates. No viewport/letterbox
/// coordinates, image bytes, or unbounded stroke storage in the document.
public struct MarkupPoint: Equatable, Sendable {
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

public struct MarkupDocument: Equatable, Sendable {
    public static let maximumStrokes=128
    public private(set) var strokes:[MarkupStroke]=[]
    private var undone:[MarkupStroke]=[]
    public init() {}
    public var canRedo:Bool { !undone.isEmpty }
    @discardableResult public mutating func add(_ stroke:MarkupStroke)->Bool {
        guard strokes.count<Self.maximumStrokes else { return false }
        strokes.append(stroke);undone.removeAll();return true
    }
    public mutating func undo() { if let last=strokes.popLast() { undone.append(last) } }
    public mutating func redo() { if let last=undone.popLast() { strokes.append(last) } }
}
