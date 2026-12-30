// SPDX-License-Identifier: MIT
import SwiftUI
import CoreGraphics

/// A comparison of two already-rendered, same-size samples. Never decodes
/// or generates a substitute image, and never modifies the underlying grade.
struct VisionSampleWipe: View {
    let before: CGImage?
    let after: CGImage?
    let beforeLabel: String
    let afterLabel: String
    @Binding var fraction: Double

    var body: some View {
        if let before, let after, before.width == after.width, before.height == after.height,
           before.width > 0, before.height > 0 {
            VStack(spacing:6) {
                GeometryReader { proxy in
                    let fit = min(proxy.size.width/CGFloat(before.width),
                                  proxy.size.height/CGFloat(before.height))
                    let w = CGFloat(before.width)*fit,h = CGFloat(before.height)*fit
                    let f = CGFloat(fraction.isFinite ? min(1,max(0,fraction)) : 0.5)
                    ZStack(alignment:.topLeading) {
                        Image(decorative:after,scale:1).resizable().frame(width:w,height:h)
                        Image(decorative:before,scale:1).resizable().frame(width:w,height:h)
                            .mask(alignment:.leading) { Rectangle().frame(width:w*f,height:h) }
                        Rectangle().fill(.white).frame(width:1,height:h).offset(x:w*f)
                        HStack {
                            Text(beforeLabel)
                            Spacer()
                            Text(afterLabel)
                        }.font(.caption.weight(.medium)).padding(6)
                    }.frame(width:w,height:h)
                     .position(x:proxy.size.width/2,y:proxy.size.height/2)
                }.aspectRatio(Double(before.width)/Double(before.height),contentMode:.fit)
                Slider(value:$fraction,in:0...1)
                    .frame(minHeight:44)
                    .accessibilityLabel("Before and after comparison")
            }
        } else {
            ContentUnavailableView("Comparison unavailable",systemImage:"rectangle.split.2x1",
                description:Text("Both matching source samples are required."))
        }
    }
}
