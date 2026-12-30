// SPDX-License-Identifier: MIT
import Foundation

/// A direct drag on the fitted, unrotated source picture. Inputs are
/// normalized to the image (not to its viewport or letterbox). Starting
/// outside the image is refused; a drag leaving the image is safely clipped.
public enum PrivacyRegionDrawing {
    public static let minimumExtent = 0.03

    public static func region(startX: Double,startY: Double,endX: Double,endY: Double) -> UnitRegion? {
        guard [startX,startY,endX,endY].allSatisfy(\.isFinite),
              (0...1).contains(startX),(0...1).contains(startY) else {return nil}
        let ex=max(0,min(1,endX)),ey=max(0,min(1,endY))
        let left=min(startX,ex),top=min(startY,ey),right=max(startX,ex),bottom=max(startY,ey)
        let w=min(1-left,right-left),h=min(1-top,bottom-top)
        guard w>=minimumExtent,h>=minimumExtent else{return nil}
        return UnitRegion(x:left,y:top,width:w,height:h)
    }
}
