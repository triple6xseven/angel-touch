// SPDX-License-Identifier: MIT
import SwiftUI
import CoreGraphics
import EditingCore

/// Both monitors use the SAME bounded, upright source sample. This is a
/// representative crop review, not a second player or a claim of exact
/// export pixels or measured subject tracking.
struct VisionCropSample: View {
    let image: CGImage?
    let primary: UnitRegion?
    let webcam: UnitRegion?
    let cameraFraction: Double

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text("Reframed sample").font(.caption.weight(.medium))
            if let image,let primary,let main=crop(image,region:primary),
               webcam == nil || webcam.flatMap({crop(image,region:$0)}) != nil,
               cameraFraction.isFinite,cameraFraction>0,cameraFraction<1 {
                GeometryReader { proxy in
                    VStack(spacing:0) {
                        if let webcam,let camera=crop(image,region:webcam) {
                            Image(decorative:camera,scale:1).resizable().scaledToFill()
                                .frame(width:proxy.size.width,height:proxy.size.height*cameraFraction).clipped()
                        }
                        Image(decorative:main,scale:1).resizable().scaledToFill()
                            .frame(width:proxy.size.width,height:proxy.size.height*(webcam == nil ? 1 : 1-cameraFraction)).clipped()
                    }
                }.aspectRatio(9.0/16.0,contentMode:.fit)
                    .background(.black).clipShape(RoundedRectangle(cornerRadius:8))
                    .accessibilityLabel("Decoded reframed sample")
                    .accessibilityIdentifier("vision.reframe.decodedSample")
            } else {
                ContentUnavailableView("Sample unavailable",systemImage:"crop")
            }
            Text("Manual source-region review. The editor renders the applied layout.")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(8).modifier(VisionPanel())
    }

    private func crop(_ image:CGImage,region:UnitRegion)->CGImage? {
        let w=Double(image.width),h=Double(image.height)
        let x=floor(region.x*w),y=floor(region.y*h)
        let right=ceil((region.x+region.width)*w),bottom=ceil((region.y+region.height)*h)
        let rect=CGRect(x:x,y:y,width:right-x,height:bottom-y)
            .intersection(CGRect(x:0,y:0,width:w,height:h))
        guard !rect.isNull,!rect.isEmpty else{return nil}
        return image.cropping(to:rect)
    }
}

/// Actual source-position thumbnail requests via the existing cache and
/// decoder admission. They are sampled stills, not tracking evidence.
struct VisionSourceStrip: View {
    let asset: MediaAsset
    let clip: Clip
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text("Source samples").font(.caption.weight(.medium))
            HStack(spacing:6) {
                ForEach(0..<3) { i in
                    let length=max(1,clip.sourceDurationTicks)
                    let tick=clip.sourceStartTicks+(i==0 ? 0 : i==1 ? (length-1)/2 : length-1)
                    TimelineThumbnailView(asset:asset,sourceTick:tick)
                        .aspectRatio(16.0/9.0,contentMode:.fit)
                }
            }
        }.padding(8).modifier(VisionPanel())
    }
}
