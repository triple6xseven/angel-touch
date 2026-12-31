// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Source cue navigation for the review draft only, not a player seek,
/// dynamic word timing, or a new persistent caption representation.
struct VisionCaptionStrip: View {
    let drafts:[VisionCueDraft]
    let sourceRange:Range<Int64>?
    @Binding var selected:UUID?
    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            Text("Source cue timing").font(.caption.weight(.semibold))
            if let sourceRange,let ruler=VisionCueRuler(drafts:drafts,range:sourceRange) {
                GeometryReader { area in
                    ZStack(alignment:.leading) {
                        RoundedRectangle(cornerRadius:7).fill(VisionChrome.raised)
                        ForEach(ruler.spans) { span in
                            let length=Double(sourceRange.upperBound-sourceRange.lowerBound)
                            let w=area.size.width*Double(span.range.upperBound-span.range.lowerBound)/length
                            let x=area.size.width*Double(span.range.lowerBound-sourceRange.lowerBound)/length
                            RoundedRectangle(cornerRadius:4)
                                .fill(VisionChrome.accent.opacity(selected==span.id ? 0.9:0.45))
                                .overlay {
                                    if w>54 { Text(span.text).font(.caption2).lineLimit(1).padding(2) }
                                }
                                .overlay { RoundedRectangle(cornerRadius:4).strokeBorder(
                                    span.clipped ? .orange : selected==span.id ? .white : .clear) }
                                .frame(width:w,height:max(1,area.size.height-8)).offset(x:x)
                        }
                    }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onEnded {
                        selected=ruler.hit(fraction:Double($0.location.x/max(1,area.size.width)))
                    })
                }.frame(height:44).accessibilityLabel("Cue intervals on source clock")
                 .accessibilityIdentifier("vision.caption.ruler")
                 .accessibilityValue(ruler.spans.first(where:{$0.id==selected})?.text ?? "No cue selected")
                 .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: if let next=ruler.adjacent(to:selected,forward:true){selected=next}
                    case .decrement: if let next=ruler.adjacent(to:selected,forward:false){selected=next}
                    @unknown default:break
                    }
                 }
                HStack {
                    Button { selected=ruler.adjacent(to:selected,forward:false) } label:{
                        Label("Previous cue",systemImage:"chevron.left").frame(minHeight:44)
                    }.disabled(ruler.adjacent(to:selected,forward:false)==nil)
                    Spacer(minLength:4)
                    Button { selected=ruler.adjacent(to:selected,forward:true) } label:{
                        Label("Next cue",systemImage:"chevron.right").frame(minHeight:44)
                    }.disabled(ruler.adjacent(to:selected,forward:true)==nil)
                }.buttonStyle(.bordered)
            } else { Text("Source timing unavailable").font(.caption).foregroundStyle(.secondary) }
            Text("Select a review row, not a playing word. Orange marks clipped timing.")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(8).modifier(VisionPanel())
    }
}
