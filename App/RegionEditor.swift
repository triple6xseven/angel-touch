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

    init(_ region: UnitRegion) {
        left = region.x; top = region.y
        right = region.x + region.width; bottom = region.y + region.height
    }
    var region: UnitRegion? {
        UnitRegion(x: left, y: top, width: right - left, height: bottom - top)
    }

    enum Edge: String, CaseIterable {
        case left = "Left", top = "Top", right = "Right", bottom = "Bottom"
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

    func rect(in size: CGSize) -> CGRect {
        CGRect(x: CGFloat(left) * size.width, y: CGFloat(top) * size.height,
               width: CGFloat(right - left) * size.width, height: CGFloat(bottom - top) * size.height)
    }
}

struct RegionEditor: View {
    private enum Mode: Hashable { case single, dual }
    private enum Focus: Hashable { case primary, webcam }
    let clip: Clip
    let asset: MediaAsset
    let apply: (ClipVisualLayout?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode: Mode
    @State private var focus: Focus = .primary
    @State private var primary: RegionEdges
    @State private var webcam: RegionEdges
    @State private var fraction: Double
    @State private var image: CGImage?
    @State private var previewError: String?
    @State private var loading = true

    init(clip: Clip, asset: MediaAsset, apply: @escaping (ClipVisualLayout?) -> Void) {
        self.clip = clip
        self.asset = asset
        self.apply = apply
        let layout = clip.visualLayout
        let starter = UnitRegion(x: 0.04, y: 0.04, width: 0.30, height: 0.38) ?? .full
        _mode = State(initialValue: layout?.webcam == nil ? .single : .dual)
        _primary = State(initialValue: RegionEdges(layout?.primary ?? .full))
        _webcam = State(initialValue: RegionEdges(layout?.webcam ?? starter))
        _fraction = State(initialValue: max(0.01, min(0.99, layout?.cameraFraction ?? 0.30)))
    }

    private var activeAccent: Color { focus == .primary ? EditorPalette.mint : EditorPalette.lavender }
    private var valid: Bool {
        guard primary.region != nil else { return false }
        return mode == .single || webcam.region != nil
    }
    private var proposed: ClipVisualLayout? {
        let previous = clip.visualLayout
        let previousPrimary = previous?.primary ?? .full
        // Preserve the original value bit-for-bit when the user has not moved
        // its edges; subtraction can otherwise perturb a saved width by 1 ULP.
        let primaryRegion = primary == RegionEdges(previousPrimary) ? previousPrimary : primary.region
        guard let region = primaryRegion else { return nil }
        if mode == .single {
            return region == .full ? nil : ClipVisualLayout(primary: region,
                cameraFraction: previous?.webcam == nil ? previous?.cameraFraction ?? 0.30 : 0.30)
        }
        let window: UnitRegion?
        if let prior = previous?.webcam, webcam == RegionEdges(prior) { window = prior }
        else { window = webcam.region }
        guard let window else { return nil }
        return ClipVisualLayout(primary: region, webcam: window, cameraFraction: fraction)
    }
    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0...1)))
    }
    private func edge(_ edge: RegionEdges.Edge) -> Binding<Double> {
        Binding {
            (focus == .primary ? primary : webcam)[edge]
        } set: { value in
            if focus == .primary { primary[edge] = value }
            else { webcam[edge] = value }
        }
    }
    private func fullFrame() {
        mode = .single; focus = .primary
        primary = RegionEdges(.full)
        webcam = RegionEdges(UnitRegion(x: 0.04, y: 0.04, width: 0.30, height: 0.38) ?? .full)
        fraction = 0.30
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Picker("Framing layout", selection: $mode) {
                        Text("Single crop").tag(Mode.single)
                        Text("MultiView").tag(Mode.dual)
                    }.pickerStyle(.segmented)
                    sourcePanel
                    if mode == .dual {
                        Picker("Active source window", selection: $focus) {
                            Text("Gameplay").tag(Focus.primary)
                            Text("Webcam").tag(Focus.webcam)
                        }.pickerStyle(.segmented)
                    }
                    boundsPanel
                    if mode == .dual { outputPanel }
                    Button("Restore full source") { fullFrame() }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .buttonStyle(.bordered)
                }.padding(16).frame(maxWidth: 760).frame(maxWidth: .infinity)
            }
            .background(EditorPalette.ground)
            .navigationTitle("Framing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard valid else { return }
                        apply(proposed)
                        dismiss()
                    }.disabled(!valid || proposed == clip.visualLayout)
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
        }
        .presentationDetents([.large])
    }

    private var sourcePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Original source").font(.headline)
                Spacer()
                Text(asset.filename).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            GeometryReader { proxy in
                if let image {
                    let sourceAspect = CGFloat(image.width) / CGFloat(image.height)
                    let w = min(proxy.size.width, proxy.size.height * sourceAspect)
                    let h = w / sourceAspect
                    ZStack(alignment: .topLeading) {
                        Image(decorative: image, scale: 1).resizable().frame(width: w, height: h)
                        boundary(primary, in: CGSize(width: w, height: h),
                                 accent: EditorPalette.mint, selected: focus == .primary)
                        if mode == .dual {
                            boundary(webcam, in: CGSize(width: w, height: h),
                                     accent: EditorPalette.lavender, selected: focus == .webcam)
                        }
                    }.frame(width: w, height: h).clipped()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .center, spacing: 8) {
                        if loading { ProgressView() }
                        else { Image(systemName: "photo.badge.exclamationmark").font(.title2) }
                        Text(loading ? "Loading source frame" : previewError ?? "No preview")
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 185).background(.black, in: RoundedRectangle(cornerRadius: 9))
            if mode == .dual {
                HStack(spacing: 12) {
                    Label("Gameplay source", systemImage: "square").foregroundStyle(EditorPalette.mint)
                    Label("Webcam source", systemImage: "square").foregroundStyle(EditorPalette.lavender)
                }.font(.caption2.weight(.semibold))
            }
            Text("Move the source edges below. The next editor preview shows the rendered result.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private func boundary(_ edges: RegionEdges, in size: CGSize, accent: Color, selected: Bool) -> some View {
        let rect = edges.rect(in: size)
        return Rectangle()
            .fill(accent.opacity(selected ? 0.12 : 0.04))
            .overlay { Rectangle().strokeBorder(accent, lineWidth: selected ? 2 : 1) }
            .frame(width: max(0, rect.width), height: max(0, rect.height))
            .offset(x: rect.origin.x, y: rect.origin.y)
            .accessibilityHidden(true)
    }

    private var boundsPanel: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(mode == .single ? "Crop edges" : focus == .primary ? "Gameplay edges" : "Webcam edges")
                    .font(.headline)
                Spacer()
                Button("Full region") {
                    if focus == .primary { primary = RegionEdges(.full) }
                    else { webcam = RegionEdges(.full) }
                }.font(.caption).frame(minHeight: 44)
            }
            ForEach(RegionEdges.Edge.allCases, id: \.self) { side in
                HStack(spacing: 10) {
                    Text(side.rawValue).font(.caption).frame(width: 42, alignment: .leading)
                    Slider(value: edge(side), in: 0...1).tint(activeAccent)
                        .accessibilityLabel(side.rawValue + " source edge")
                    Text(percent(edge(side).wrappedValue)).font(.caption.monospacedDigit())
                        .frame(minWidth: 50, alignment: .trailing)
                }.frame(minHeight: 44)
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private var outputPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Vertical output").font(.headline)
            HStack(alignment: .center, spacing: 14) {
                GeometryReader { proxy in
                    VStack(spacing: 0) {
                        Rectangle().fill(EditorPalette.lavender.opacity(0.25))
                            .overlay { Text("CAM").font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.5) }
                            .frame(height: proxy.size.height * fraction)
                        Rectangle().fill(EditorPalette.mint.opacity(0.18))
                            .overlay { Text("GAME").font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.5) }
                            .frame(height: proxy.size.height * (1 - fraction))
                    }.clipped().overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(EditorPalette.hairline) }
                }.frame(width: 68, height: 120).clipShape(RoundedRectangle(cornerRadius: 5))
                    .accessibilityLabel("Output schematic, webcam at top, gameplay at bottom")
                VStack(alignment: .leading) {
                    Text("Webcam height · " + percent(fraction)).font(.subheadline.monospacedDigit())
                    Slider(value: $fraction, in: 0.01...0.99).tint(EditorPalette.lavender)
                        .accessibilityLabel("Webcam output height")
                    Text("Both zones use the same source time; audio plays once. New MultiView edits switch the project canvas to 9:16.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(12).background(EditorPalette.panel, in: RoundedRectangle(cornerRadius: 14))
    }
}
