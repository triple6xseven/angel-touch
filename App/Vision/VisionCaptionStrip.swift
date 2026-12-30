// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Legacy cue-level ruler. Real group projection will be supplied by #56;
/// this never infers word boundaries or draws an invented waveform.
struct VisionCaptionStrip: View {
    let cues: [CaptionCue]
    let sourceStart: Int64
    let sourceDuration: Int64
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text("Source cue timing").font(.caption.weight(.semibold))
            GeometryReader { area in
                ZStack(alignment:.leading) {
                    RoundedRectangle(cornerRadius:7).fill(VisionChrome.raised)
                    if sourceDuration>0 {
                        ForEach(Array(cues.enumerated()),id:\.offset) { _,cue in
                            let left=max(sourceStart,cue.startTicks)
                            let end=cue.startTicks.addingReportingOverflow(cue.durationTicks)
                            let selectedEnd=sourceStart.addingReportingOverflow(sourceDuration)
                            if !end.overflow,!selectedEnd.overflow {
                                let right=min(end.partialValue,selectedEnd.partialValue)
                                if left<right {
                                    let w=area.size.width*CGFloat(Double(right-left)/Double(sourceDuration))
                                    let x=area.size.width*CGFloat(Double(left-sourceStart)/Double(sourceDuration))
                                    RoundedRectangle(cornerRadius:4).fill(VisionChrome.accent.opacity(0.55))
                                        .overlay {
                                            if w>54 { Text(cue.text).font(.caption2).lineLimit(1).padding(2) }
                                        }.frame(width:w,height:max(1,area.size.height-8)).offset(x:x)
                                }
                            }
                        }
                    }
                }
            }.frame(height:44).accessibilityLabel("Cue intervals on source clock")
            Text("No waveform or individual word timing is inferred.").font(.caption2).foregroundStyle(.secondary)
        }.padding(8).modifier(VisionPanel())
    }
}
