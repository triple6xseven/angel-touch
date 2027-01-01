import SwiftUI
import CoreGraphics
import EditingCore

// Region controls use normalized, display-oriented source edges. They do not
// estimate pixels from the size of the preview or from the project's letterbox.
private struct RegionEdges: Equatable {
    var left: Double
    var top: Double
    var right: Double
    var bottom: Double
    private let original: UnitRegion

    init(_ region: UnitRegion) {
        original = region
        left = region.x; top = region.y
        right = region.x + region.width; bottom = region.y + region.height
    }
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.left == rhs.left && lhs.top == rhs.top &&
        lhs.right == rhs.right && lhs.bottom == rhs.bottom
    }
    var region: UnitRegion? {
        // Preserve the exact input after a source is reordered or selected.
        if self == RegionEdges(original) { return original }
        return UnitRegion(x: left, y: top, width: right - left, height: bottom - top)
    }

    enum Edge: String, CaseIterable {
        case left = "Left", top = "Top", right = "Right", bottom = "Bottom"

        var cropEdge: CropEdge {
            switch self {
            case .left: return .left
            case .top: return .top
            case .right: return .right
            case .bottom: return .bottom
            }
        }
        var opposite: Edge {
            switch self {
            case .left: return .right
            case .top: return .bottom
            case .right: return .left
            case .bottom: return .top
            }
        }
        func count(in size: EditingSize) -> Int {
            switch self {
            case .left, .right: return size.width
            case .top, .bottom: return size.height
            }
        }
    }
    subscript(edge: Edge) -> Double {
        get {
            switch edge {
            case .left: return left
            case .top: return top
            case .right: return right
            case .bottom: return bottom
            }
        }
        set {
            // Keep at least the existing span or 1%, whichever is smaller,
            // so an already valid tiny source region can still be edited.
            let minWidth = min(0.01, right - left)
            let minHeight = min(0.01, bottom - top)
            let next = max(0, min(1, newValue))
            switch edge {
            case .left: left = max(0, min(next, right - minWidth))
            case .top: top = max(0, min(next, bottom - minHeight))
            case .right: right = min(1, max(next, left + minWidth))
            case .bottom: bottom = min(1, max(next, top + minHeight))
            }
        }
    }

    /// Pixel-space validation already happened in CropMagnet. Do not use the
    /// legacy 1% slider clamp here: a one-pixel-wide region is a legal edit.
    mutating func setSnapped(_ edge: Edge, to value: Double) {
        guard self[edge] != value else { return }
        var next = self
        switch edge {
        case .left: next.left = value
        case .top: next.top = value
        case .right: next.right = value
        case .bottom: next.bottom = value
        }
        if next.region != nil { self = next }
    }

    func rect(in size: CGSize) -> CGRect {
        CGRect(x: CGFloat(left) * size.width, y: CGFloat(top) * size.height,
               width: CGFloat(right - left) * size.width, height: CGFloat(bottom - top) * size.height)
    }
}

struct RegionEditor: View {
    @Environment(\.editorPalette) private var palette
    private enum Mode: Hashable { case single, dual }
    private enum Focus: Hashable { case primary, webcam, extra(Int) }
    let clip: Clip
    let asset: MediaAsset
    let canvasSize: EditingSize?
    let apply: (ClipVisualLayout?) -> Void
    private let startingLayout: ClipVisualLayout?
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode
    @State private var focus: Focus = .primary
    @State private var primary: RegionEdges
    @State private var webcam: RegionEdges
    @State private var extras: [RegionEdges]
    @State private var fraction: Double
    @State private var image: CGImage?
    @State private var previewError: String?
    @State private var loading = true
    @State private var sourceSize: EditingSize?
    @State private var geometryLoaded = false
    @State private var magnetEnabled = true
    @State private var nudgeEdge: RegionEdges.Edge = .left
    @State private var showPrecision = false

    init(clip: Clip, asset: MediaAsset, canvasSize: EditingSize? = nil, initialLayout: ClipVisualLayout? = nil,
         apply: @escaping (ClipVisualLayout?) -> Void) {
        self.clip = clip
        self.asset = asset
        self.canvasSize = canvasSize
        self.apply = apply
        let layout = initialLayout ?? clip.visualLayout
        self.startingLayout = layout
        let starter = UnitRegion(x: 0.04, y: 0.04, width: 0.30, height: 0.38) ?? .full
        _mode = State(initialValue: layout?.webcam == nil ? .single : .dual)
        _primary = State(initialValue: RegionEdges(layout?.primary ?? .full))
        _webcam = State(initialValue: RegionEdges(layout?.webcam ?? starter))
        _extras = State(initialValue: (layout?.extraWindows ?? []).map(RegionEdges.init))
        _fraction = State(initialValue: max(0.01, min(0.99, layout?.cameraFraction ?? 0.30)))
    }

    private var activeAccent: Color { focus == .primary ? palette.mint : palette.lavender }
    private var valid: Bool {
        guard primary.region != nil else { return false }
        guard mode == .dual else { return true }
        guard webcam.region != nil, extras.allSatisfy({ $0.region != nil }),
              let layout=proposed else { return false }
        if let size=outputSize {
            return CompositionGeometry.stackedViews(layout:layout,canvasSize:size) != nil
        }
        return true
    }
    private var proposed: ClipVisualLayout? {
        let previous = startingLayout
        // Each draft region retains its own original value even after it
        // moves to another output slot.
        guard let region = primary.region else { return nil }
        if mode == .single {
            return region == .full ? nil : ClipVisualLayout(primary: region,
                cameraFraction: previous?.webcam == nil ? previous?.cameraFraction ?? 0.30 : 0.30)
        }
        guard let window = webcam.region else { return nil }
        let additional = extras.compactMap(\.region)
        guard additional.count == extras.count else { return nil }
        return ClipVisualLayout(primary: region, webcam: window, cameraFraction: fraction, extraWindows:additional)
    }
    private var blocked: Bool { mode == .dual && !FramingInteraction.permits(layout: proposed,hasMotion: clip.motion != nil) }
    private var outputSize: EditingSize? {
        guard let canvasSize else { return nil }
        return FramingInteraction.outputCanvas(current: canvasSize,
            enteringStack: mode == .dual && clip.visualLayout?.webcam == nil)
    }
    private var changesCanvas: Bool {
        guard let current = canvasSize, let output = outputSize else { return false }
        return current != output
    }
    private var applyTitle: String {
        guard changesCanvas, let output = outputSize else { return String(localized: "Apply") }
        return String(localized: "Apply") + " · \(output.width) × \(output.height)"
    }
    private var canvasCropEdit: PhotoEdit {
        var draft=PhotoEdit()
        draft.setUprightFreeCrop(activeEdges.region ?? .full)
        return draft
    }
    private func commitCanvasCrop(_ draft: PhotoEdit) {
        guard let old=activeEdges.region,let next=draft.freeCrop else{return}
        let result=magnetEnabled && sourceSize != nil
            ? sourceSize.map {FramingInteraction.magnetized(from:old,to:next,size:$0)} ?? next
            : next
        if result != old {replaceActiveEdges(RegionEdges(result))}
    }
    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0...1)))
    }
    private var activeEdges: RegionEdges {
        switch focus {
        case .primary: return primary
        case .webcam: return webcam
        case .extra(let index): return extras.indices.contains(index) ? extras[index] : primary
        }
    }
    private func replaceActiveEdges(_ value: RegionEdges) {
        switch focus {
        case .primary: primary = value
        case .webcam: webcam = value
        case .extra(let index):
            if extras.indices.contains(index) { extras[index] = value }
        }
    }
    private func addSourceWindow() {
        guard mode == .dual, extras.count < ClipVisualLayout.maximumExtraWindows else { return }
        let starter = UnitRegion(x: extras.isEmpty ? 0.66 : 0.34, y:0.04, width:0.30, height:0.38) ?? .full
        extras.append(RegionEdges(starter))
        focus = .extra(extras.count - 1)
    }
    private var focusedUpperIndex: Int? {
        switch focus {
        case .primary: return nil
        case .webcam: return 0
        case .extra(let index): return extras.indices.contains(index) ? index + 1 : nil
        }
    }
    private func selectUpper(_ index: Int) {
        focus = index == 0 ? .webcam : .extra(index - 1)
    }
    private func updateUpperWindows(_ layout: ClipVisualLayout, focusIndex: Int) {
        guard let first = layout.webcam else { return }
        webcam = RegionEdges(first)
        extras = layout.extraWindows.map(RegionEdges.init)
        selectUpper(focusIndex)
    }
    private func moveSourceWindow(_ delta: Int) {
        guard let index = focusedUpperIndex,
              let next = proposed?.movingUpperWindow(from: index,to: index + delta) else { return }
        updateUpperWindows(next,focusIndex:index+delta)
    }
    private func removeSourceWindow() {
        guard let index = focusedUpperIndex,
              let next = proposed?.removingUpperWindow(at:index) else { return }
        updateUpperWindows(next,focusIndex:min(index,next.upperWindows.count-1))
    }
    private var canRemoveSourceWindow: Bool {
        focusedUpperIndex != nil && !extras.isEmpty
    }

    private func sourceChip(_ target: Focus, index: Int, title: LocalizedStringKey) -> some View {
        let selected = focus == target
        return Button {
            focus = target
        } label: {
            Text(title).font(.caption.weight(selected ? .semibold : .medium))
                .lineLimit(1).minimumScaleFactor(0.75)
                .frame(minWidth:44,maxWidth:.infinity,minHeight:44)
                .background(selected ? palette.raised : palette.panel,
                            in: RoundedRectangle(cornerRadius:10))
                .foregroundStyle(selected ? activeAccent : Color.secondary)
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(selected ? [.isSelected] : [])
            .accessibilityIdentifier("framing.zone.\(index)")
    }

    /// Keep selection and Add visible while the user scrolls the source,
    /// preview or precision controls. All buttons retain a 44pt target.
    private var sourceSwitcher: some View {
        HStack(spacing:4) {
            sourceChip(.primary,index:0,title:"Gameplay")
            sourceChip(.webcam,index:1,title:extras.isEmpty ? "Webcam" : "Zone 2")
            ForEach(extras.indices,id:\.self) { i in
                sourceChip(.extra(i),index:i+2,title:"Zone \(i + 3)")
            }
            Button(action:addSourceWindow) {
                Image(systemName:"plus").font(.body.weight(.semibold))
                    .frame(width:44,height:44)
                    .background(palette.raised,in:RoundedRectangle(cornerRadius:10))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel("Add source")
                .accessibilityIdentifier("framing.zone.add")
                .disabled(extras.count >= ClipVisualLayout.maximumExtraWindows)
        }
    }
    private func sourceAction(_ symbol: String, label: LocalizedStringKey, id: String,
                              enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action:action) {
            Image(systemName:symbol).font(.subheadline.weight(.semibold))
                .frame(width:44,height:44).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled)
            .accessibilityLabel(Text(label)).accessibilityIdentifier(id)
    }
    private var sourceTitle: LocalizedStringKey {
        if mode == .single { return "Original source" }
        switch focus {
        case .primary: return "Gameplay source"
        case .webcam: return extras.isEmpty ? "Webcam source" : "Additional source"
        case .extra: return "Additional source"
        }
    }
    private var edgeTitle: LocalizedStringKey {
        if mode == .single { return "Crop edges" }
        switch focus {
        case .primary: return "Gameplay edges"
        case .webcam: return extras.isEmpty ? "Webcam edges" : "Additional source edges"
        case .extra: return "Additional source edges"
        }
    }
    private func edge(_ side: RegionEdges.Edge) -> Binding<Double> {
        Binding {
            activeEdges[side]
        } set: { value in
            nudgeEdge = side
            var next = activeEdges
            guard value != next[side] else { return }
            if magnetEnabled, let size = sourceSize {
                let proposed: Double? = CropMagnet.position(proposed: value,
                    opposite: next[side.opposite], edge: side.cropEdge, pixelCount: side.count(in: size))
                // Invalid snaps leave the chosen region alone, not move its
                // opposite boundary or silently fall back to a coarser slider.
                guard let proposed else { return }
                next.setSnapped(side, to: proposed)
            } else {
                next[side] = value
            }
            replaceActiveEdges(next)
        }
    }
    private func edgeLabel(_ side: RegionEdges.Edge) -> String {
        let value = activeEdges[side]
        guard let size = sourceSize else { return percent(value) }
        let px = value * Double(side.count(in: size))
        return px.formatted(.number.grouping(.never).precision(.fractionLength(0...2))) + " px"
    }
    private func nudgedEdges(_ delta: Int) -> RegionEdges? {
        guard let size = sourceSize else { return nil }
        let side = nudgeEdge
        var next = activeEdges
        let proposed: Double? = CropMagnet.nudge(current: next[side],
            opposite: next[side.opposite], edge: side.cropEdge, pixelCount: side.count(in: size), delta: delta)
        guard let proposed else { return nil }
        next.setSnapped(side, to: proposed)
        return next == activeEdges ? nil : next
    }
    private func nudge(_ delta: Int) {
        if let next = nudgedEdges(delta) { replaceActiveEdges(next) }
    }
    private func fullFrame() {
        mode = .single; focus = .primary
        primary = RegionEdges(.full)
        webcam = RegionEdges(UnitRegion(x: 0.04, y: 0.04, width: 0.30, height: 0.38) ?? .full)
        fraction = 0.30
        extras = []
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let landscape=proxy.size.width > 600 && proxy.size.width > proxy.size.height * 1.25
                VStack(spacing:8) {
                    Picker("Framing layout", selection: $mode) {
                        Text("Single crop").tag(Mode.single)
                        Text("MultiView").tag(Mode.dual)
                    }.pickerStyle(.segmented)
                    if mode == .dual { sourceSwitcher }
                    if landscape {
                        HStack(alignment:.top,spacing:10) {
                            ScrollView {
                                sourcePanel(height:max(95,proxy.size.height-(mode == .dual ? 205 : 155)))
                            }.scrollBounceBehavior(.basedOnSize)
                                .frame(width:max(200,proxy.size.width*0.46))
                            ScrollView { controls }
                                .scrollBounceBehavior(.basedOnSize)
                        }
                    } else {
                        ScrollView {
                            VStack(alignment:.leading,spacing:12) {
                                sourcePanel(height:min(350,max(210,proxy.size.height*0.41)))
                                controls
                            }
                        }.scrollBounceBehavior(.basedOnSize)
                    }
                }.padding(12).frame(maxWidth:900).frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.top)
            }
            .background(palette.ground)
            .navigationTitle("Framing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(applyTitle) {
                        guard valid,!blocked else { return }
                        apply(proposed)
                        dismiss()
                    }.disabled(!valid || blocked || proposed == clip.visualLayout)
                        .accessibilityIdentifier("framing.apply")
                }
            }
        }
        .onChange(of: mode) { _, value in if value == .single { focus = .primary } }
        .task {
            do {
                image = try await MediaAnalysis.previewThumbnail(asset: asset, clip: clip)
                if image == nil { previewError = "No representative frame is available." }
            } catch is CancellationError {
                return
            } catch {
                previewError = "Cannot load the source frame: " + error.localizedDescription
            }
            loading = false
#if DEBUG
            if image != nil,ProcessInfo.processInfo.arguments.contains("--angel-framing-demo") {
                let marker=FileManager.default.temporaryDirectory.appendingPathComponent("angel-framing-ready")
                try? Data("ready".utf8).write(to:marker,options:.atomic)
            }
#endif
        }
        .task {
            do {
                sourceSize = try await SourcePixelGeometry.dimensions(for: asset)
            } catch is CancellationError {
                return
            } catch {
                sourceSize = nil
            }
            geometryLoaded = true
        }
        .presentationDetents([.large])
    }

    private var controls: some View {
        VStack(alignment:.leading,spacing:10) {
            if mode == .dual {
                if blocked {
                    Label("Choose None in Motion before switching to MultiView.",systemImage:"exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            outputPanel
            DisclosureGroup(isExpanded:$showPrecision) {
                boundsPanel
            } label: {
                Label("Precision edges",systemImage:"ruler").font(.subheadline.weight(.semibold))
                    .frame(minHeight:44)
            }.padding(.horizontal,12).background(palette.panel,in:RoundedRectangle(cornerRadius:14))
            Button("Restore full source") { fullFrame() }
                .frame(maxWidth:.infinity,minHeight:44).buttonStyle(.bordered)
        }
    }

    private func sourcePanel(height:CGFloat) -> some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:2) {
                VStack(alignment:.leading,spacing:2) {
                    Text(sourceTitle)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(activeAccent)
                    if let size=sourceSize {
                        Text(String(localized:"Source pixels") + " · \(size.width) × \(size.height)").font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength:0)
                if mode == .dual,let index=focusedUpperIndex,!extras.isEmpty {
                    sourceAction("arrow.left",label:"Move source left",id:"framing.zone.left",enabled:index>0) {
                        moveSourceWindow(-1)
                    }
                    sourceAction("arrow.right",label:"Move source right",id:"framing.zone.right",enabled:index<extras.count) {
                        moveSourceWindow(1)
                    }
                    sourceAction("minus.circle",label:"Remove source",id:"framing.zone.remove",enabled:canRemoveSourceWindow) {
                        removeSourceWindow()
                    }
                }
            }.frame(minHeight:mode == .dual ? 44 : 0)
            ZStack {
                if let image {
                    PhotoCropFrameCanvas(edit:canvasCropEdit,original:image,sourceSize:sourceSize,onCommit:commitCanvasCrop)
                        .id(focus)
                } else {
                    VStack(spacing:6) {
                        if loading {ProgressView()} else {Image(systemName:"photo.badge.exclamationmark")}
                        Text(loading ? "Loading source frame" : previewError ?? "No preview")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding()
                }
            }.frame(height:height).background(.black,in:RoundedRectangle(cornerRadius:9))
            Text("Drag a corner to resize freely; drag inside to move the frame.")
                .font(.caption).foregroundStyle(.secondary)
            if sourceSize != nil {
                Toggle("Pixel magnet",isOn:$magnetEnabled).font(.caption).tint(activeAccent)
                    .frame(minHeight:32)
            }
        }.padding(10).background(palette.panel,in:RoundedRectangle(cornerRadius:14))
    }

    private var boundsPanel: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(edgeTitle)
                    .font(.headline)
                Spacer()
                Button("Full region") {
                    replaceActiveEdges(RegionEdges(.full))
                }.font(.caption).frame(minHeight: 44)
            }
            if sourceSize == nil {
                Text(geometryLoaded ? "Exact pixel grid unavailable. Percentage controls only." : "Checking original pixel grid…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(RegionEdges.Edge.allCases, id: \.self) { side in
                HStack(spacing: 10) {
                    Text(side.rawValue).font(.caption).frame(width: 42, alignment: .leading)
                    Slider(value: edge(side), in: 0...1).tint(activeAccent)
                        .accessibilityLabel(side.rawValue + " source edge")
                    Text(edgeLabel(side)).font(.caption.monospacedDigit())
                        .lineLimit(1).minimumScaleFactor(0.75)
                        .frame(minWidth: sourceSize == nil ? 50 : 72, alignment: .trailing)
                        .accessibilityLabel(side.rawValue + " edge position, " + edgeLabel(side))
                }.frame(minHeight: 44)
            }
            if sourceSize != nil {
                HStack(spacing: 8) {
                    Picker("Nudge edge", selection: $nudgeEdge) {
                        ForEach(RegionEdges.Edge.allCases, id: \.self) { side in
                            Text(side.rawValue).tag(side)
                        }
                    }.pickerStyle(.menu).accessibilityLabel("Edge to nudge")
                    Spacer(minLength: 4)
                    Button("−1 px") { nudge(-1) }
                        .disabled(nudgedEdges(-1) == nil)
                        .accessibilityLabel("Decrease selected edge by one source pixel")
                    Button("+1 px") { nudge(1) }
                        .disabled(nudgedEdges(1) == nil)
                        .accessibilityLabel("Increase selected edge by one source pixel")
                }.buttonStyle(.bordered).frame(minHeight: 44)
            }
        }.padding(12).background(palette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    /// Small upright source thumbnail only. Use production placement policy
    /// (fit for single, fill per stacked zone), not a misleading schematic.
    private func outputImage(_ image:CGImage, source:UnitRegion, destination:CanvasFrame,
                             canvas:EditingSize, display:CGSize, mode:LayerScaling) -> some View {
        let grid=sourceSize ?? EditingSize(width:image.width,height:image.height)
        let placed=grid.flatMap { CompositionGeometry.place(source:source,sourceSize:$0,destination:destination,canvasSize:canvas,mode:mode) }
        return Group {
            if let placed {
                let r=placed.source
                let rect=CGRect(x:r.x*Double(image.width),y:r.y*Double(image.height),
                                width:r.width*Double(image.width),height:r.height*Double(image.height))
                    .integral.intersection(CGRect(x:0,y:0,width:image.width,height:image.height))
                if let cropped=image.cropping(to:rect) {
                    let d=placed.destination
                    Image(decorative:cropped,scale:1).resizable().interpolation(.high)
                        .frame(width:display.width*CGFloat(d.width),height:display.height*CGFloat(d.height))
                        .position(x:display.width*CGFloat(d.x+d.width/2),y:display.height*CGFloat(d.y+d.height/2))
                }
            }
        }
    }

    private var outputPanel: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text("Framing preview").font(.subheadline.weight(.semibold))
                Spacer()
                if let canvas=outputSize {
                    Text(String(localized:"Timeline canvas") + " · \(canvas.width) × \(canvas.height)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            HStack(alignment:.center,spacing:10) {
                if let image,let canvas=outputSize,let full=CanvasFrame(x:0,y:0,width:1,height:1) {
                    GeometryReader { proxy in
                        let aspect=CGFloat(canvas.width)/CGFloat(canvas.height)
                        let w=min(proxy.size.width,proxy.size.height*aspect)
                        let size=CGSize(width:w,height:w/aspect)
                        ZStack {
                            Color.black
                            if mode == .dual,let layout=proposed,
                               let layers=CompositionGeometry.stackedViews(layout:layout,canvasSize:canvas) {
                                ForEach(layers.indices,id:\.self) { i in
                                    outputImage(image,source:layers[i].source,destination:layers[i].destination,canvas:canvas,display:size,mode:.fill)
                                }
                            } else if mode == .single,let region=primary.region {
                                outputImage(image,source:region,destination:full,canvas:canvas,display:size,mode:.fit)
                            }
                        }.frame(width:size.width,height:size.height).clipped()
                            .frame(maxWidth:.infinity,maxHeight:.infinity)
                    }.frame(width:100,height:135).accessibilityLabel("Framing preview before effects")
                }
                VStack(alignment:.leading,spacing:6) {
                    if mode == .dual {
                        Text(String(localized:"Upper row height") + " · " + percent(fraction)).font(.caption.monospacedDigit())
                        Slider(value:$fraction,in:0.01...0.99).tint(palette.lavender)
                            .accessibilityLabel("Upper row output height")
                        if changesCanvas {
                            Text("Apply resizes the active timeline canvas to 9:16.")
                                .font(.caption.weight(.semibold)).foregroundStyle(palette.lavender)
                        }
                        Text("Same source time; audio plays once.").font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("Fits the selected crop into the current project canvas.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Preview before motion and effects.").font(.caption2).foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            if asset.kind == .image && sourceSize != nil {
                Text("Preview uses a reduced-size source; export can use the original photo.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }.padding(10).background(palette.panel,in:RoundedRectangle(cornerRadius:14))
    }
}
