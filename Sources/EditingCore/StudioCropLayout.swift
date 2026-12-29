import Foundation

/// Preserve the actual width-limited image, spend otherwise empty portrait
/// height on the crop controls. Keep a scroll fallback for tall/short layouts.
public enum StudioCropLayout {
    public static func shelfHeight(width:Double,height:Double,sourceWidth:Double,sourceHeight:Double)->Double {
        guard width.isFinite,height.isFinite,sourceWidth.isFinite,sourceHeight.isFinite,
              width>0,height>0,sourceWidth>0,sourceHeight>0 else {return 206}
        let widthFittedHeight=max(1,width-38)*sourceHeight/sourceWidth
        let preferred=widthFittedHeight+72 // crop margins + comparison/action row
        let minimumShelf=min(206,max(112,height*0.31))
        let maximumShelf=min(354,max(minimumShelf,height-preferred-4))
        return min(height*0.62,maximumShelf)
    }
}
