// SPDX-License-Identifier: MIT
import Foundation

/// A temporary, display-only view into an aspect-fitted project canvas.
/// The desired center is normalized to the actual picture, not screen pixels.
/// Resizing clamps the visible center without overwriting the user's anchor.
public struct InspectionViewport: Equatable, Sendable {
    public static let maximumZoom = 6.0
    public let zoom: Double
    public let centerX: Double
    public let centerY: Double

    public init(zoom: Double = 1, centerX: Double = 0.5, centerY: Double = 0.5) {
        let scale = zoom.isFinite ? min(Self.maximumZoom, max(1, zoom)) : 1
        self.zoom = scale
        self.centerX = scale == 1 || !centerX.isFinite ? 0.5 : min(1,max(0,centerX))
        self.centerY = scale == 1 || !centerY.isFinite ? 0.5 : min(1,max(0,centerY))
    }

    public static func fittedSize(view: CGSize, canvas: CGSize) -> CGSize? {
        guard [view.width,view.height,canvas.width,canvas.height].allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let scale = min(view.width/canvas.width,view.height/canvas.height)
        let size = CGSize(width:canvas.width*scale,height:canvas.height*scale)
        guard size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else { return nil }
        return size
    }

    public func visibleCenter(view: CGSize, canvas: CGSize) -> CGPoint {
        guard let fitted = Self.fittedSize(view:view,canvas:canvas) else { return CGPoint(x:0.5,y:0.5) }
        func bound(_ center: Double, _ viewport: CGFloat, _ image: CGFloat) -> CGFloat {
            let edge = min(0.5, Double(viewport)/(2*Double(image)*zoom))
            return CGFloat(min(1-edge,max(edge,center)))
        }
        return CGPoint(x:bound(centerX,view.width,fitted.width),y:bound(centerY,view.height,fitted.height))
    }

    /// Keep the point originally beneath the two-finger midpoint under the
    /// new midpoint. Translation with constant separation is pure panning.
    public func gesturing(view: CGSize, canvas: CGSize, from: CGPoint, to: CGPoint,
                          magnification: Double) -> Self {
        guard let fitted=Self.fittedSize(view:view,canvas:canvas),
              magnification.isFinite,magnification>0,
              [from.x,from.y,to.x,to.y].allSatisfy({$0.isFinite}) else { return self }
        let newZoom=min(Self.maximumZoom,max(1,zoom*magnification))
        guard newZoom>1 else { return Self() }
        let current=visibleCenter(view:view,canvas:canvas)
        let mid=CGPoint(x:view.width/2,y:view.height/2)
        let anchorX=Double(current.x)+Double(from.x-mid.x)/(Double(fitted.width)*zoom)
        let anchorY=Double(current.y)+Double(from.y-mid.y)/(Double(fitted.height)*zoom)
        let x=anchorX-Double(to.x-mid.x)/(Double(fitted.width)*newZoom)
        let y=anchorY-Double(to.y-mid.y)/(Double(fitted.height)*newZoom)
        let proposed=Self(zoom:newZoom,centerX:x,centerY:y)
        let clamped=proposed.visibleCenter(view:view,canvas:canvas)
        return Self(zoom:newZoom,centerX:Double(clamped.x),centerY:Double(clamped.y))
    }
}
