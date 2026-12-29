// SPDX-License-Identifier: MIT
import Foundation

/// Conservative subject-fit suggestion from measured matte support. The
/// preview matte may be lower resolution than the source. Round OUTWARD
/// before adding room for the outline and guided upsampling. This is an
/// explicit reversible crop suggestion, not a proof of segmentation.
public enum QuickPhotoSubjectFit {
    public static func rect(support: PixelRect, mask: EditingSize, source: EditingSize,
                            style: QuickPhotoCutout) -> PixelRect? {
        guard max(mask.width,mask.height)<=1600,max(source.width,source.height)<=4096,
              support.x>=0,support.y>=0,support.width>0,support.height>0,
              support.x<mask.width,support.y<mask.height,
              support.width<=mask.width-support.x,support.height<=mask.height-support.y else {return nil}
        func lower(_ value:Int,_ from:Int,_ to:Int)->Int {value*to/from}
        func upper(_ value:Int,_ from:Int,_ to:Int)->Int {(value*to+from-1)/from}
        let margin=Int(ceil(Double(min(source.width,source.height))*(0.025+style.outline*0.012)))+2
        let x=max(0,lower(support.x,mask.width,source.width)-margin)
        let y=max(0,lower(support.y,mask.height,source.height)-margin)
        let r=min(source.width,upper(support.x+support.width,mask.width,source.width)+margin)
        let b=min(source.height,upper(support.y+support.height,mask.height,source.height)+margin)
        guard r>x,b>y else {return nil}
        return PixelRect(x:x,y:y,width:r-x,height:b-y)
    }
}
