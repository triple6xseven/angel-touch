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
            if selected == .transform {
                let crop=clip.visualLayout?.primary ?? .full
                if let action=commands[.transform] {
                    Button(action:action) {
                        HStack {Label("Crop and framing",systemImage:"crop");Spacer();Image(systemName:"chevron.right")}
                            .frame(minHeight:44)
                    }.buttonStyle(.plain).accessibilityIdentifier("vision.inspector.crop")
                }
                field("Source X",percent(crop.x))
                field("Source Y",percent(crop.y))
                field("Source width",percent(crop.width))
                field("Source height",percent(crop.height))
                if clip.visualLayout?.webcam != nil { Text("MultiView").font(.caption).foregroundStyle(VisionChrome.accent) }
            } else if selected == .info {
                field("File",asset.filename)
                field("Type",asset.kind.rawValue)
                field("Start",seconds(clip.sourceStartTicks))
                field("Source duration",seconds(clip.sourceDurationTicks))
                field("Timeline duration",seconds(clip.timelineDurationTicks))
            } else if let action=commands[selected] {
                Button(action:action) {
                    Label("Open "+selected.title,systemImage:selected.icon)
                        .frame(maxWidth:.infinity,minHeight:44)
                        .background(VisionChrome.raised,in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain).accessibilityIdentifier("vision.inspector.open."+selected.rawValue)
            } else {
                Text("Not available for this clip").font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup("More editing tools",isExpanded:$expanded) { extraTools() }
                .font(.subheadline.weight(.medium)).frame(minHeight:44)
        }.padding(9).modifier(VisionPanel())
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
