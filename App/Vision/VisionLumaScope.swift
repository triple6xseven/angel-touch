// SPDX-License-Identifier: MIT
import SwiftUI
@preconcurrency import CoreGraphics

/// A display-only luma scope of the actual bounded SDR grade sample.
/// Not a calibrated HDR or legal-range video signal measurement.
struct VisionLumaScope: View {
    private nonisolated static let columns=128, levels=64, rows=72
    let image: CGImage?
    @State private var bins: [UInt16] = []
    @State private var identity: ObjectIdentifier?

    private var requested: ObjectIdentifier? { image.map { ObjectIdentifier($0) } }

    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text("Opaque SDR sample luma").font(.caption.weight(.semibold))
            if identity == requested, bins.count == Self.columns*Self.levels {
                Canvas { context,size in
                    var grid=Path()
                    for i in [0,25,50,75,100] {
                        let y=size.height*CGFloat(i)/100
                        grid.move(to:.init(x:0,y:y));grid.addLine(to:.init(x:size.width,y:y))
                    }
                    context.stroke(grid,with:.color(VisionChrome.border),lineWidth:1)
                    let w=size.width/CGFloat(Self.columns),h=size.height/CGFloat(Self.levels)
                    var points=Path()
                    for x in 0..<Self.columns {
                        for l in 0..<Self.levels where bins[x*Self.levels+l] > 0 {
                            points.addRect(.init(x:CGFloat(x)*w,y:size.height-CGFloat(l+1)*h,width:max(w,0.5),height:max(h,0.5)))
                        }
                    }
                    context.fill(points,with:.color(.white.opacity(0.7)))
                }.frame(minHeight:48).accessibilityLabel("Measured SDR source sample luma")
            } else {
                Text(image == nil ? "Sample unavailable" : "Measuring sample…")
                    .font(.caption).foregroundStyle(.secondary).frame(minHeight:44)
            }
        }.task(id:requested) {
            bins=[];identity=nil
            guard let image, let id=requested else{return}
            let worker=Task.detached(priority:.utility) { Self.measure(image) }
            let measured=await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
            guard !Task.isCancelled,requested==id else{return}
            bins=measured;identity=id
        }
    }

    private nonisolated static func measure(_ image:CGImage)->[UInt16] {
        let w=columns,h=rows
        guard image.width>0,image.height>0,image.width<=512,image.height<=512,
              let space=CGColorSpace(name:CGColorSpace.sRGB) else{return []}
        var bytes=[UInt8](repeating:0,count:w*h*4)
        let rendered=bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base=raw.baseAddress,
                  let bitmap=CGContext(data:base,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                      space:space,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue |
                          CGBitmapInfo.byteOrder32Big.rawValue) else{return false}
            bitmap.interpolationQuality = .low
            bitmap.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            return true
        }
        guard rendered,!Task.isCancelled else{return []}
        var result=[UInt16](repeating:0,count:w*levels)
        for y in 0..<h {
            for x in 0..<w {
                let p=(y*w+x)*4
                guard bytes[p+3]==255 else{continue}
                let value=(0.2126*Double(bytes[p])+0.7152*Double(bytes[p+1])+0.0722*Double(bytes[p+2]))/255
                let l=min(levels-1,max(0,Int(value*Double(levels-1))))
                result[x*levels+l]+=1
            }
        }
        return result
    }
}
