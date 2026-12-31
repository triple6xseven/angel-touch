// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Slots contain real, host-owned views and closures. This module owns only
/// arrangement; it never creates an AVPlayer, project/history, analysis job,
/// media cache or editorial draft. Wide and scrollable compact modes use
/// identical region IDs and the same host state.
struct VisionRegionContent: Identifiable {
    let role: VisionRegion
    let scrolls: Bool
    let view: @MainActor (CGSize?) -> AnyView
    var id: VisionRegion { role }

    @MainActor init<V: View>(_ role: VisionRegion, scrolls: Bool = false,
                  @ViewBuilder view: @escaping @MainActor (CGSize?) -> V) {
        self.role = role; self.scrolls = scrolls
        self.view = { AnyView(view($0)) }
    }
}

struct VisionWorkspace: View {
    let surface: VisionSurface
    let regions: [VisionRegionContent]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        GeometryReader { area in
            let plan = VisionWorkspaceLayout.make(surface:surface,
                width:Double(area.size.width),height:Double(area.size.height),
                accessibility:typeSize.isAccessibilitySize || typeSize == .xxxLarge || typeSize == .xxLarge)
            if plan.flow == .wide {
                ZStack(alignment: .topLeading) {
                    ForEach(ordered) { item in
                        if let rect = plan.regions[item.role] {
                            let size = CGSize(width: rect.width, height: rect.height)
                            wideContent(item, size:size)
                                .frame(width:size.width,height:size.height,alignment:.topLeading)
                                .offset(x:rect.x,y:rect.y)
                                .accessibilityIdentifier("vision." + surface.rawValue + "." + item.role.rawValue)
                        }
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            } else {
                ScrollView {
                    VStack(alignment:.leading,spacing:10) {
                        ForEach(ordered) { item in
                            // No fixed height for the inspector or controls:
                            // long localized labels and large type can reflow.
                            item.view(nil).frame(maxWidth:.infinity,alignment:.leading)
                                .accessibilityIdentifier("vision." + surface.rawValue + "." + item.role.rawValue)
                        }
                    }.padding(12)
                }
            }
        }
        .background(VisionChrome.ground.ignoresSafeArea())
        .environment(\.editorPalette, VisionChrome.palette)
        .tint(VisionChrome.accent)
        .accessibilityIdentifier("vision.workspace." + surface.rawValue)
    }

    private var ordered: [VisionRegionContent] {
        surface.order.compactMap { role in regions.first { $0.role == role } }
    }

    @ViewBuilder private func wideContent(_ item: VisionRegionContent, size: CGSize) -> some View {
        if item.scrolls {
            ScrollView {
                item.view(size).frame(maxWidth:.infinity,alignment:.topLeading)
            }.scrollIndicators(.visible)
        } else {
            item.view(size)
        }
    }
}

/// The user-approved six arrangements share the same shell and tokens.
/// Every pane is supplied by its existing controller/owner.
struct VisionEditorWorkspace: View {
    let header: VisionRegionContent
    let preview: VisionRegionContent
    let inspector: VisionRegionContent
    let timeline: VisionRegionContent
    let commands: VisionRegionContent
    var body: some View {
        VisionWorkspace(surface:.edit,regions:[header,preview,inspector,timeline,commands])
    }
}
struct VisionDirectorWorkspace: View {
    let header: VisionRegionContent
    let source: VisionRegionContent
    let reframed: VisionRegionContent
    let inspector: VisionRegionContent
    let filmstrip: VisionRegionContent
    let commands: VisionRegionContent
    var body: some View {
        VisionWorkspace(surface:.director,regions:[header,source,reframed,inspector,filmstrip,commands])
    }
}
struct VisionCaptionsWorkspace: View {
    let header: VisionRegionContent
    let preview: VisionRegionContent
    let timeline: VisionRegionContent
    let transcript: VisionRegionContent
    let correction: VisionRegionContent
    let style: VisionRegionContent
    var body: some View {
        VisionWorkspace(surface:.captions,regions:[header,preview,timeline,transcript,correction,style])
    }
}
struct VisionColorWorkspace: View {
    let header: VisionRegionContent
    let sample: VisionRegionContent
    let looks: VisionRegionContent
    let controls: VisionRegionContent
    let curves: VisionRegionContent
    let commands: VisionRegionContent
    var body: some View {
        VisionWorkspace(surface:.color,regions:[header,sample,looks,controls,curves,commands])
    }
}
struct VisionVelocityWorkspace: View {
    let header: VisionRegionContent
    let preview: VisionRegionContent
    let graph: VisionRegionContent
    let inspector: VisionRegionContent
    let timeline: VisionRegionContent
    let commands: VisionRegionContent
    var body: some View {
        VisionWorkspace(surface:.velocity,regions:[header,preview,graph,inspector,timeline,commands])
    }
}
