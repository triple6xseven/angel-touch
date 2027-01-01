import Foundation

/// Size the crop inspector for the workspace rather than the photo's
/// orientation. Turning a photo changes the fitted image, not the available
/// scrolling surface or the bottom rail. Compact screens retain scrolling.
public enum StudioCropLayout {
    public static func shelfHeight(width:Double,height:Double,sourceWidth:Double,sourceHeight:Double)->Double {
        guard width.isFinite,height.isFinite,sourceWidth.isFinite,sourceHeight.isFinite,
              width>0,height>0,sourceWidth>0,sourceHeight>0 else {return 206}
        return min(354,height*0.52)
    }
}
