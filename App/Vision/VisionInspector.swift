// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

enum VisionInspectorTab: String, CaseIterable, Hashable {
    case transform, color, effects, audio, info
    var title: String { rawValue.capitalized }
    var icon: String {
        switch self {
        case .transform: "viewfinder"
        case .color: "circle.hexagongrid"
        case .effects: "sparkles"
        case .audio: "waveform"
        case .info: "info.circle"
        }
    }
}

/// Compact inspector for real selected-clip metadata and actual host routes.
/// Cropping is not relabelled as generic affine scale/opacity; those mockup
/// controls must wait for a corresponding editing model and renderer.
struct VisionInspector<ExtraTools: View>: View {
    let clip: Clip
    let asset: MediaAsset
    let commands: [VisionInspectorTab: () -> Void]
    @ViewBuilder let extraTools: () -> ExtraTools
    @State private var selected = VisionInspectorTab.transform
    @State private var expanded = false

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:4) {
                    ForEach(VisionInspectorTab.allCases,id:\.self) { tab in
                        Button { selected=tab } label: {
                            VStack(spacing:4) {
                                Image(systemName:tab.icon).font(.subheadline)
                                Text(tab.title).font(.caption2.weight(.medium))
                            }.frame(minWidth:61,minHeight:44)
                             .foregroundStyle(selected==tab ? VisionChrome.accent : .secondary)
                             .background(selected==tab ? VisionChrome.raised : .clear,in: RoundedRectangle(cornerRadius:7))
                        }.buttonStyle(.plain)
                         .accessibilityAddTraits(selected==tab ? .isSelected : [])
                         .accessibilityIdentifier("vision.inspector."+tab.rawValue)
                    }
                }
            }
            Divider()
            if let facts=VisionClipFacts(clip:clip,asset:asset) {
                if selected == .transform {
                    route(.transform,title:"Crop and framing",icon:"crop",identifier:"vision.inspector.crop")
                    let crop=facts.primaryRegion
                    field("Source X",percent(crop.x))
                    field("Source Y",percent(crop.y))
                    field("Source width",percent(crop.width))
                    field("Source height",percent(crop.height))
                    if let camera=facts.cameraFraction { field("MultiView camera height",percent(camera)) }
                } else if selected == .info {
                    field("File",asset.filename)
                    field("Type",asset.kind.rawValue)
                    field("Source start",seconds(facts.source.lowerBound))
                    field("Source end",seconds(facts.source.upperBound))
                    field("Timeline start",seconds(facts.timeline.lowerBound))
                    field("Timeline end",seconds(facts.timeline.upperBound))
                    field("Playback",rate(facts.rate))
                    field("Stored source cues",facts.storedCueCount.map { String($0) } ?? "No stored result")
                } else if selected == .color {
                    route(.color,title:"Open Color")
                    if let grade=facts.grade {
                        field("Exposure",String(format:"%+.2f EV",Double(grade.exposureQuarterStops)/4))
                        field("Contrast","\(grade.contrastPercent)%")
                        field("Saturation","\(grade.saturationPercent)%")
                        field("Warmth","\(grade.warmthPercent)%")
                    }
                } else if selected == .effects {
                    route(.effects,title:"Open Effects")
                    field("Stored timed effects","\(facts.effectStyles.count)")
                    ForEach(Array(facts.effectStyles.enumerated()),id:\.offset) { _,style in
                        field("Effect",style.rawValue)
                    }
                } else {
                    route(.audio,title:"Open Audio")
                    if let envelope=facts.envelope {
                        field("Stored gain","\(envelope.gainPercent)%")
                        field("Source fade in",seconds(envelope.fadeInTicks))
                        field("Source fade out",seconds(envelope.fadeOutTicks))
                        field("Envelope source start",seconds(envelope.sourceStartTicks))
                    } else {
                        Text("No custom gain envelope").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("These are stored edit settings, not measured audio levels.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } else {
                Text("Selected source or interval unavailable").font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("More editing tools",isExpanded:$expanded) { extraTools() }
                .font(.subheadline.weight(.medium)).frame(minHeight:44)
        }.padding(9).modifier(VisionPanel())
    }

    @ViewBuilder private func route(_ tab:VisionInspectorTab,title:String,icon:String?=nil,identifier:String?=nil)->some View {
        if let action=commands[tab] {
            Button(action:action) {
                Label(title,systemImage:icon ?? tab.icon)
                    .frame(maxWidth:.infinity,minHeight:44)
                    .background(VisionChrome.raised,in:RoundedRectangle(cornerRadius:8))
            }.buttonStyle(.plain)
             .accessibilityIdentifier(identifier ?? ("vision.inspector.open."+tab.rawValue))
        } else {
            Text("Not available for this clip").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func rate(_ value:VisionClipFacts.Rate)->String {
        switch value {
        case .unit: "1×"
        case .reverse: "Reverse"
        case .constant(let speed): speed.label
        case .variable(let count): "Velocity · \(count) sections"
        }
    }

    private func field(_ title:String,_ value:String)->some View {
        HStack(spacing:8) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength:4)
            Text(value).font(.caption.monospacedDigit()).multilineTextAlignment(.trailing)
        }.frame(minHeight:30).padding(.horizontal,5)
    }
    private func percent(_ value:Double)->String { value.formatted(.percent.precision(.fractionLength(0...1))) }
    private func seconds(_ ticks:Int64)->String { String(format:"%.2fs",Double(ticks)/Double(Project.timescale)) }
}
