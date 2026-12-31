// SPDX-License-Identifier: MIT
import Foundation

/// Transient identity of the source and canvas that were shown in Framing.
/// Never stored in project files. A separate file fingerprint is checked by
/// the platform host before it commits the edit.
public struct FramingEditContext: Equatable, Sendable {
    public let clip: Clip
    public let asset: MediaAsset
    public let epoch: UUID
    public let canvasWidth: Int
    public let canvasHeight: Int

    public init(clip: Clip, asset: MediaAsset, epoch: UUID, canvasWidth: Int, canvasHeight: Int) {
        self.clip=clip; self.asset=asset; self.epoch=epoch
        self.canvasWidth=canvasWidth; self.canvasHeight=canvasHeight
    }

    /// Reviewed background scans can target their original clip while the
    /// user selects a different one. Direct Framing requires its selection.
    public func matches(project: Project, epoch currentEpoch: UUID,
                        selected: Clip?, requireSelection: Bool) -> Bool {
        epoch == currentEpoch && clip.assetID == asset.id && asset.kind != .audio &&
        project.canvasWidth == canvasWidth && project.canvasHeight == canvasHeight &&
        project.clips.contains(clip) && project.assets.contains(asset) &&
        (!requireSelection || selected == clip)
    }
}

/// Framing admission and direct manipulation use the same source grid as
/// the precision controls. No display-space values are stored in a project.
public enum FramingInteraction {
    /// Adding the first stacked layout can suggest a portrait canvas, but an
    /// existing portrait sequence already has a deliberate output resolution.
    /// The preview and commit must use this same admission rule.
    public static func outputCanvas(current: EditingSize, enteringStack: Bool) -> EditingSize {
        guard enteringStack, current.width >= current.height else { return current }
        return EditingSize(width: 1080, height: 1920) ?? current
    }

    public static func permits(layout: ClipVisualLayout?, hasMotion: Bool) -> Bool {
        layout?.webcam == nil || !hasMotion
    }

    /// On direct move, preserve the span (including a legacy off-grid span).
    /// On resize, snap only the changed edge and keep the opposite pinned.
    public static func magnetized(from original: UnitRegion, to proposed: UnitRegion,
                                 size: EditingSize) -> UnitRegion {
        func axis(_ a: Double, _ span: Double, _ b: Double, _ nextSpan: Double,
                  count: Int, lower: CropEdge, upper: CropEdge) -> (Double, Double) {
            let oldEnd = a + span, nextEnd = b + nextSpan
            let movedLower = abs(b-a)>1e-12, movedUpper=abs(nextEnd-oldEnd)>1e-12
            if !movedLower && !movedUpper { return (a,span) }
            if movedLower && movedUpper && abs(span-nextSpan)<1e-12 {
                let origin=min(1-span,max(0,(b*Double(count)).rounded()/Double(count)))
                return (origin,span)
            }
            if movedLower && movedUpper {
                // Both corners own this axis. Snap the proposed pair against
                // itself, not the old opposite edge, preserving legal travel.
                let pixels = Double(count)
                let lo = min(count - 1, max(0, Int((b * pixels).rounded())))
                let hi = max(lo + 1, min(count, Int((nextEnd * pixels).rounded())))
                return (Double(lo) / pixels, Double(hi - lo) / pixels)
            }
            var lo=a, hi=oldEnd
            if movedLower {
                guard let x=CropMagnet.position(proposed:b,opposite:hi,edge:lower,pixelCount:count) else {return (a,span)}
                lo=x
            }
            if movedUpper {
                guard let x=CropMagnet.position(proposed:nextEnd,opposite:lo,edge:upper,pixelCount:count) else {return (a,span)}
                hi=x
            }
            return (lo,hi-lo)
        }
        let x=axis(original.x,original.width,proposed.x,proposed.width,count:size.width,lower:.left,upper:.right)
        let y=axis(original.y,original.height,proposed.y,proposed.height,count:size.height,lower:.top,upper:.bottom)
        return UnitRegion(x:x.0,y:y.0,width:min(x.1,1-x.0),height:min(y.1,1-y.0)) ?? original
    }
}
