// SPDX-License-Identifier: MIT
import SwiftUI
import CoreGraphics
import EditingCore

/// Both monitors use the SAME bounded, upright source sample. This is a
/// representative crop review, not a second player or a claim of exact
/// export pixels or measured subject tracking.
struct VisionCropSample: View {
    let image: CGImage?
    let draft: ClipVisualLayout?
    let existing: ClipVisualLayout?
    let currentCanvas: CanvasResolution?

    private struct SampleLayer {
        let image: CGImage
        let destination: UnitRegion
    }

    private var preview: (CanvasResolution, [SampleLayer])? {
        guard let image, let draft, let currentCanvas,
              let source = EditingSize(width: image.width, height: image.height) else { return nil }
        let canvas = VisionFramingProjection.canvas(current: currentCanvas, existing: existing, draft: draft)
        guard let placements = VisionFramingProjection.placements(layout: draft, sampleSize: source, canvas: canvas) else { return nil }
        let layers = placements.compactMap { placed -> SampleLayer? in
            guard let bitmap = crop(image, region: placed.source) else { return nil }
            return SampleLayer(image:bitmap, destination:placed.destination)
        }
        return layers.count == placements.count ? (canvas,layers) : nil
    }

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text("Reframed sample").font(.caption.weight(.medium))
            if let (canvas,layers) = preview {
                Text("Proposed canvas \(canvas.width) × \(canvas.height)")
                    .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                GeometryReader { proxy in
                    ZStack(alignment:.topLeading) {
                        Color.black
                        ForEach(layers.indices,id:\.self) { i in
                            let layer=layers[i], rect=layer.destination
                            Image(decorative:layer.image,scale:1).resizable()
                                .frame(width:proxy.size.width*rect.width,height:proxy.size.height*rect.height)
                                .offset(x:proxy.size.width*rect.x,y:proxy.size.height*rect.y)
                        }
                    }.clipped()
                }.aspectRatio(Double(canvas.width)/Double(canvas.height),contentMode:.fit)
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
