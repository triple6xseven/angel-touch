import SwiftUI
import EditingCore

/// Same mounted editor and recipe as Cutout/Looks/Retouch. UIKit's shared
/// touch surface separates one-finger ink from two-finger navigation.
struct StudioMarkupStage: View {
    @ObservedObject var session: StudioSession
    @Binding var viewport: MarkupViewport
    let tool: MarkupKind
    let color: MarkupColor
    let width: Double
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var points: [MarkupPoint] = []
    @State private var snapped: MarkupStroke?
    @State private var touchAnchor: StudioMarkupAnchor?
    @State private var screenPoint: CGPoint?
    @State private var timer: Task<Void, Never>?
    @State private var token = UUID()
    @State private var snapUntil = Date.distantPast
    @State private var pendingMark: MarkupStroke?

    var body: some View {
        GeometryReader { area in
            if let original = session.original, let image = session.preview,
               let geometry = PhotoMarkupGeometry(edit: session.edit, width: original.width, height: original.height),
               geometry.crop.width == image.width, geometry.crop.height == image.height {
                let factor = max(0.001, min(area.size.width / CGFloat(image.width),
                                           area.size.height / CGFloat(image.height)))
                let size = CGSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
                let source = CGSize(width: geometry.width, height: geometry.height)
                ZStack {
                    ZStack {
                        Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        Canvas { context, _ in
                            let temporary = snapped ?? draft ?? (session.rendering ? pendingMark : nil)
                            if let temporary {
                                var transform = MarkupPainter.projection(geometry, factor: factor)
                                if let path = MarkupPainter.path(temporary, size: source).copy(using: &transform) {
                                    context.stroke(Path(path),
                                                   with: .color(Color(cgColor: MarkupPainter.color(temporary.color))),
                                                   style: StrokeStyle(lineWidth: MarkupPainter.lineWidth(temporary, size: source) * factor,
                                                                      lineCap: .round, lineJoin: .round))
                                }
                            }
                        }.allowsHitTesting(false)
                    }
                    .frame(width: size.width, height: size.height).clipped()
                    .scaleEffect(CGFloat(viewport.scale))
                    .rotationEffect(.radians(viewport.angle))
                    .position(x: area.size.width * (0.5 + viewport.panX),
                              y: area.size.height * (0.5 + viewport.panY))
                    .allowsHitTesting(false)
                    MarkupTouchSurface { event in
                        receive(event, area: area.size, size: size, geometry: geometry)
                    }
                }
                .frame(width: area.size.width, height: area.size.height).clipped()
                .accessibilityLabel("Markup preview")
                .onChange(of: area.size) { _, _ in cancel() }
                .onChange(of: geometry) { _, _ in cancel(); pendingMark = nil }
            } else if let image=session.preview {
                // A crop render may still be running. Preserve the last
                // accepted pixels; do not mount a touch surface on stale geometry.
                Image(decorative:image,scale:1).resizable().interpolation(.high)
                    .aspectRatio(contentMode:.fit)
                    .frame(width:area.size.width,height:area.size.height)
                    .scaleEffect(CGFloat(viewport.scale))
                    .rotationEffect(.radians(viewport.angle))
                    .position(x:area.size.width*(0.5+viewport.panX),y:area.size.height*(0.5+viewport.panY))
                    .clipped().allowsHitTesting(false)
                    .accessibilityLabel("Markup preview")
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: tool) { _, _ in cancel() }
        .onChange(of: color) { _, _ in cancel() }
        .onChange(of: width) { _, _ in cancel() }
        .onChange(of: session.recipe) { _, _ in
            // A submitted mark already lives in this recipe; the pending
            // decoration survives only until the replacement frame arrives.
            cancel()
            if let pendingMark, !session.recipe.markup.contains(pendingMark) { self.pendingMark = nil }
        }
        .onChange(of: session.rendering) { _, active in
            if !active { pendingMark = nil }
        }
        .onChange(of: phase) { _, active in if active != .active { cancel(); pendingMark = nil } }
        .onDisappear { cancel(); pendingMark = nil }
    }

    private var draft: MarkupStroke? {
        guard let first = points.first, let last = points.last else { return nil }
        return MarkupStroke(kind: tool, points: tool == .ink ? points : [first, last],
                            color: color, width: width)
    }

    private func point(_ p: CGPoint, area: CGSize, size: CGSize,
                       geometry: PhotoMarkupGeometry) -> MarkupPoint? {
        guard let local = viewport.localPoint(screenX: Double(p.x), screenY: Double(p.y),
                                             viewportWidth: Double(area.width), viewportHeight: Double(area.height),
                                             imageWidth: Double(size.width), imageHeight: Double(size.height),
                                             contentTurns: 0) else { return nil }
        return geometry.sourcePoint(x: local.x * Double(geometry.crop.width),
                                    y: local.y * Double(geometry.crop.height))
    }

    private func receive(_ event: MarkupTouchSurface.Event, area: CGSize, size: CGSize,
                         geometry: PhotoMarkupGeometry) {
        switch event {
        case .pan(let delta):
            cancel()
            if area.width > 0, area.height > 0 {
                viewport.pan(dx: Double(delta.x / area.width), dy: Double(delta.y / area.height))
            }
        case .zoom(let factor): cancel(); viewport.zoom(by: factor)
        case .rotate(let delta): cancel(); viewport.rotate(by: delta)
        case .rotationEnded:
            cancel()
            var next = viewport; next.snapCardinal()
            if next != viewport {
                snapUntil = Date().addingTimeInterval(reduceMotion ? 0 : 0.18)
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { viewport = next }
            }
        case .began(let p):
            cancel()
            guard Date() >= snapUntil, let anchor = session.markupAnchor(),
                  anchor.recipe.markup.count < MarkupDocument.maximumStrokes,
                  let q = point(p, area: area, size: size, geometry: geometry) else { return }
            touchAnchor = anchor; points = [q]; screenPoint = p
        case .moved(let p):
            guard let anchor = touchAnchor, session.markupAnchor() == anchor,
                  let q = point(p, area: area, size: size, geometry: geometry) else { cancel(); return }
            if let last = screenPoint, hypot(p.x - last.x, p.y - last.y) > 6 {
                screenPoint = p; snapped = nil; timer?.cancel(); token = UUID()
                if points.count < MarkupStroke.maximumPoints { points.append(q) }
                else { points[points.count - 1] = q }
                if tool == .ink, points.count >= 3 {
                    let expected = token, stroke = draft
                    let aspect = Double(geometry.width) / Double(geometry.height)
                    timer = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(470))
                        guard !Task.isCancelled, touchAnchor == anchor, token == expected,
                              session.markupAnchor() == anchor else { return }
                        snapped = stroke?.straightened(aspect: aspect)
                    }
                }
            }
        case .ended(let p):
            defer { cancel() }
            guard let anchor = touchAnchor, session.markupAnchor() == anchor,
                  let q = point(p, area: area, size: size, geometry: geometry) else { return }
            if let last = screenPoint, hypot(p.x - last.x, p.y - last.y) > 6 { snapped = nil }
            if snapped == nil, points.last != q {
                if points.count < MarkupStroke.maximumPoints { points.append(q) }
                else { points[points.count - 1] = q }
            }
            if let mark = snapped ?? draft, session.commitMarkup(mark, anchor: anchor) {
                pendingMark = mark
            }
        case .cancelled: cancel()
        }
    }

    private func cancel() {
        timer?.cancel(); timer = nil; token = UUID()
        points = []; snapped = nil; touchAnchor = nil; screenPoint = nil
    }
}

struct StudioMarkupControls: View {
    @Environment(\.editorPalette) private var palette
    @ObservedObject var session: StudioSession
    @Binding var tool: MarkupKind
    @Binding var color: MarkupColor
    @Binding var width: Double
    @Binding var viewport: MarkupViewport

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(MarkupKind.allCases, id: \.self) { kind in
                        Button { tool = kind } label: {
                            VStack(spacing: 3) {
                                Image(systemName: icon(kind)).font(.title3)
                                Text(LocalizedStringKey(kind.rawValue.capitalized)).font(.caption2.weight(.medium))
                            }
                            .frame(minWidth: 48, minHeight: 44)
                            .foregroundStyle(tool == kind ? palette.mint : .primary)
                            .background(tool == kind ? palette.mint.opacity(0.16) : palette.raised,
                                        in: RoundedRectangle(cornerRadius: 10))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(tool == kind ? .isSelected : [])
                    }
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    ForEach(MarkupColor.allCases, id: \.self) { shade in
                        Button { color = shade } label: {
                            Circle().fill(Color(cgColor: MarkupPainter.color(shade)))
                                .frame(width: 26, height: 26)
                                .overlay { Circle().strokeBorder(color == shade ? palette.mint : .white.opacity(0.22),
                                                                 lineWidth: color == shade ? 3 : 1) }
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(Text(LocalizedStringKey(shade.rawValue.capitalized)))
                            .accessibilityAddTraits(color == shade ? .isSelected : [])
                    }
                }
            }
            HStack {
                Text("Thickness").font(.caption.weight(.medium))
                AdjustmentRuler(value: $width, range: 0.002...0.065, label: "Markup thickness")
                Button("Fit") { viewport = MarkupViewport() }
                    .font(.caption.weight(.semibold)).frame(minWidth: 44, minHeight: 44)
            }
            HStack {
                Text("\(session.recipe.markup.count) / \(MarkupDocument.maximumStrokes)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                Button("Clear marks") { session.change { $0.markup = [] } }
                    .font(.caption.weight(.semibold)).frame(minHeight: 44)
                    .disabled(session.recipe.markup.isEmpty || session.rendering)
            }
            Text("Draw with one finger. Pinch or rotate the view with two. Marks stay with this photo.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func icon(_ kind: MarkupKind) -> String {
        switch kind {
        case .ink: "pencil.tip"
        case .line: "line.diagonal"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .ellipse: "circle"
        }
    }
}
