// SPDX-License-Identifier: MIT
import Foundation
import CoreImage
import CoreVideo
import CoreGraphics

/// The admitted grayscale movie encodes a raw-source aligned coverage
/// plane, not a color look. Decode without gamma conversion, scale in the
/// raw coordinate system, and blend against clear before placement.
enum SubjectMatteFilter {
    enum Issue:LocalizedError {
        case invalid
        var errorDescription:String? {"The selected subject matte could not be decoded. No unmasked output was produced."}
    }
    static func apply(_ image:CIImage,buffer:CVPixelBuffer,expectedSize:CGSize)throws->CIImage {
        guard CVPixelBufferGetPixelFormatType(buffer)==kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(buffer)==Int(expectedSize.width),
              CVPixelBufferGetHeight(buffer)==Int(expectedSize.height),
              expectedSize.width>0,expectedSize.height>0,
              max(expectedSize.width,expectedSize.height)<=512 else {throw Issue.invalid}
        let matte=CIImage(cvPixelBuffer:buffer,options:[.colorSpace:NSNull()])
        let source=image.extent
        guard matte.extent==CGRect(origin:.zero,size:expectedSize),
              source.origin == .zero,source.width>0,source.height>0
        else{throw Issue.invalid}
        let scaled=matte.transformed(by:CGAffineTransform(scaleX:source.width/matte.extent.width,y:source.height/matte.extent.height))
            .cropped(to:source)
        // Small lossy codec excursions at black/white may not expose the
        // old background or reduce an opaque foreground's opacity.
        let factor:CGFloat=1.0/0.96
        let conditioned=scaled.applyingFilter("CIColorMatrix",parameters:[
            "inputRVector":CIVector(x:factor,y:0,z:0,w:0),
            "inputGVector":CIVector(x:0,y:factor,z:0,w:0),
            "inputBVector":CIVector(x:0,y:0,z:factor,w:0),
            "inputBiasVector":CIVector(x:-0.02*factor,y:-0.02*factor,z:-0.02*factor,w:0)
        ]).applyingFilter("CIColorClamp").cropped(to:source)
        let clear=CIImage(color:CIColor(red:0,green:0,blue:0,alpha:0)).cropped(to:source)
        return image.applyingFilter("CIBlendWithMask",parameters:[kCIInputBackgroundImageKey:clear,kCIInputMaskImageKey:conditioned])
            .cropped(to:source)
    }
}
