// SPDX-License-Identifier: MIT
import Foundation

/// Pure presentation viewport. Store focus as a normalized coordinate of the
/// fitted image so a rotation or resizing preserves the same viewed subject.
public struct PlayerViewportZoom: Equatable, Sendable {
    public var scale: CGFloat
    public var focusX: CGFloat
    public var focusY: CGFloat

    public init(scale: CGFloat = 1, focusX: CGFloat = 0.5, focusY: CGFloat = 0.5) {
        self.scale = scale; self.focusX = focusX; self.focusY = focusY
    }

    public static func fitted(_ media: CGSize, in size: CGSize) -> CGSize {
        guard media.width > 0, media.height > 0, size.width > 0, size.height > 0 else { return size }
        let fit = min(size.width / media.width, size.height / media.height)
        return CGSize(width: media.width * fit, height: media.height * fit)
    }

    public mutating func clamp(media: CGSize, viewport: CGSize) {
        scale = min(8, max(1, scale))
        let fit = Self.fitted(media, in: viewport)
        let halfX = fit.width > 0 ? min(0.5, viewport.width / (2 * fit.width * scale)) : 0.5
        let halfY = fit.height > 0 ? min(0.5, viewport.height / (2 * fit.height * scale)) : 0.5
        focusX = min(1-halfX, max(halfX, focusX))
        focusY = min(1-halfY, max(halfY, focusY))
    }

    /// Passive geometry changes must not destroy the point a viewer was
    /// inspecting. The temporarily unavailable axis is centered on screen,
    /// while the saved normalized focus survives until deliberate interaction.
    public func displayed(media: CGSize, viewport: CGSize) -> Self {
        var copy = self
        copy.clamp(media: media, viewport: viewport)
        return copy
    }

    /// The fitted, enlarged image in viewport coordinates. Pointer hits in
    /// letterbox margins are not source pixels and must never become edits.
    public func imageRect(media: CGSize, viewport: CGSize) -> CGRect {
        guard media.width.isFinite,media.height.isFinite,viewport.width.isFinite,viewport.height.isFinite,
              media.width>0,media.height>0,viewport.width>0,viewport.height>0 else {return .zero}
        let shown=displayed(media:media,viewport:viewport)
        let fit=Self.fitted(media,in:viewport)
        let size=CGSize(width:fit.width*shown.scale,height:fit.height*shown.scale)
        let shift=shown.offset(media:media,viewport:viewport)
        return CGRect(x:(viewport.width-size.width)/2+shift.width,
                      y:(viewport.height-size.height)/2+shift.height,width:size.width,height:size.height)
    }

    public func normalizedImagePoint(at point:CGPoint,media:CGSize,viewport:CGSize)->CGPoint? {
        let rect=imageRect(media:media,viewport:viewport)
        guard !rect.isEmpty,CGRect(origin:.zero,size:viewport).contains(point),
              rect.contains(point) else {return nil}
        return CGPoint(x:(point.x-rect.minX)/rect.width,y:(point.y-rect.minY)/rect.height)
    }

    public func offset(media: CGSize, viewport: CGSize) -> CGSize {
        let fit = Self.fitted(media, in: viewport)
        return CGSize(width: (0.5-focusX) * fit.width * scale,
                      height: (0.5-focusY) * fit.height * scale)
    }

    public mutating func magnify(from original: Self, by magnification: CGFloat, anchor: CGPoint,
                         media: CGSize, viewport: CGSize) {
        guard magnification.isFinite, magnification > 0 else { return }
        let fit = Self.fitted(media, in: viewport)
        scale = min(8, max(1, original.scale * magnification))
        // Preserve the pixel underneath the pinch centroid, not always the center.
        if fit.width > 0, fit.height > 0 {
            let ax = (anchor.x - 0.5) * viewport.width / fit.width
            let ay = (anchor.y - 0.5) * viewport.height / fit.height
            focusX = original.focusX + ax / original.scale - ax / scale
            focusY = original.focusY + ay / original.scale - ay / scale
        }
        clamp(media: media, viewport: viewport)
    }

    public mutating func pan(from original: Self, translation: CGSize, media: CGSize, viewport: CGSize) {
        let fit = Self.fitted(media, in: viewport)
        scale = original.scale
        if fit.width > 0, fit.height > 0 {
            focusX = original.focusX - translation.width / (fit.width * scale)
            focusY = original.focusY - translation.height / (fit.height * scale)
        }
        clamp(media: media, viewport: viewport)
    }
}
