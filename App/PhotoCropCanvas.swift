import SwiftUI
import EditingCore

/// The crop viewport always displays the *uncropped* oriented original.
/// A drag only redraws the lightweight overlay; the renderer/history receive
/// one final normalized edit, not a series of decoded images.
struct PhotoCropCanvas: View {
    @ObservedObject var session: StudioSession
    let original: CGImage
    @State private var draft: PhotoEdit?
    @State private var base: PhotoEdit?
    @State private var handle: PhotoEdit.CropHandle?
    @State private var dragSize: CGSize?
    @State private var invalidatedDrag = false

    private let corners: [PhotoEdit.CropHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]

    var body: some View {
        GeometryReader { proxy in
            let edit = draft ?? session.edit
            let rotated = !edit.normalized.quarterTurns.isMultiple(of: 2)
            let w = CGFloat(rotated ? original.height : original.width)
            let h = CGFloat(rotated ? original.width : original.height)
            let scale = min(max(1, proxy.size.width - 18) / w, max(1, proxy.size.height - 18) / h)
            let size = CGSize(width: w * scale, height: h * scale)
            let frame = CGRect(x: (proxy.size.width - size.width) / 2,
                               y: (proxy.size.height - size.height) / 2,
                               width: size.width, height: size.height)
            if let region = edit.cropRegion(width: original.width, height: original.height) {
                let box = CGRect(x: frame.minX + CGFloat(region.x) * size.width,
                                 y: frame.minY + CGFloat(region.y) * size.height,
                                 width: CGFloat(region.width) * size.width,
                                 height: CGFloat(region.height) * size.height)
                ZStack {
                    TransparencyGrid()
                        .frame(width: size.width, height: size.height)
                        .position(x: frame.midX, y: frame.midY)
                    Image(decorative: original, scale: 1)
                        .resizable().interpolation(.high)
                        .frame(width: rotated ? size.height : size.width,
                               height: rotated ? size.width : size.height)
                        .rotationEffect(.degrees(Double(edit.normalized.quarterTurns) * 90))
                        .scaleEffect(x: edit.mirrored ? -1 : 1, y: 1)
                        .position(x: frame.midX, y: frame.midY)
                    Canvas { context, _ in
                        drawGuides(context: context, frame: frame, box: box)
                    }.allowsHitTesting(false)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .local)
                    .onChanged { value in
                        guard !invalidatedDrag else { return }
                        if base == nil {
                            base = session.edit
                            dragSize = size
                            handle = hit(value.startLocation, box: box)
                        }
                        // A task bar appearing/disappearing or a device rotation
                        // must not change the ruler beneath a held thumb.
                        guard let dragSize, dragSize == size else {
                            draft = nil; base = nil; handle = nil; invalidatedDrag = true; return
                        }
                        guard var edit = base, let handle else { return }
                        edit.adjustCrop(handle, dx: value.translation.width / dragSize.width,
                                        dy: value.translation.height / dragSize.height,
                                        width: original.width, height: original.height)
                        draft = edit
                    }
                    .onEnded { _ in
                        defer { draft = nil; base = nil; handle = nil; dragSize = nil; invalidatedDrag = false }
                        guard let base, let draft, session.edit == base else { return }
                        session.change { $0.edit = draft }
                    })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Editable crop frame")
                .accessibilityHint("Drag a corner to resize freely; drag inside to move the frame.")
                .accessibilityAction(named: Text("Move top-left inward")) { nudge(.topLeft, 0.02, 0.02) }
                .accessibilityAction(named: Text("Move top-left outward")) { nudge(.topLeft, -0.02, -0.02) }
                .accessibilityAction(named: Text("Move top-right inward")) { nudge(.topRight, -0.02, 0.02) }
                .accessibilityAction(named: Text("Move top-right outward")) { nudge(.topRight, 0.02, -0.02) }
                .accessibilityAction(named: Text("Move bottom-left inward")) { nudge(.bottomLeft, 0.02, -0.02) }
                .accessibilityAction(named: Text("Move bottom-left outward")) { nudge(.bottomLeft, -0.02, 0.02) }
                .accessibilityAction(named: Text("Move bottom-right inward")) { nudge(.bottomRight, -0.02, -0.02) }
                .accessibilityAction(named: Text("Move bottom-right outward")) { nudge(.bottomRight, 0.02, 0.02) }
                .accessibilityAction(named: Text("Left edge inward")) { nudge(.topLeft, 0.02, 0) }
                .accessibilityAction(named: Text("Left edge outward")) { nudge(.topLeft, -0.02, 0) }
                .accessibilityAction(named: Text("Right edge inward")) { nudge(.topRight, -0.02, 0) }
                .accessibilityAction(named: Text("Right edge outward")) { nudge(.topRight, 0.02, 0) }
                .accessibilityAction(named: Text("Top edge inward")) { nudge(.topLeft, 0, 0.02) }
                .accessibilityAction(named: Text("Top edge outward")) { nudge(.topLeft, 0, -0.02) }
                .accessibilityAction(named: Text("Bottom edge inward")) { nudge(.bottomLeft, 0, -0.02) }
                .accessibilityAction(named: Text("Bottom edge outward")) { nudge(.bottomLeft, 0, 0.02) }
            }
        }
        .onChange(of: session.edit) { _, value in
            if let base, value != base { draft = nil; self.base = nil; handle = nil; invalidatedDrag = true }
        }
    }

    // Keep the immediate-mode drawing outside the SwiftUI result-builder.
    // Explicit scalar and shading types also bound overload resolution in Xcode.
    private func drawGuides(context: GraphicsContext, frame: CGRect, box: CGRect) {
        var shade = Path()
        shade.addRect(frame)
        shade.addRect(box)
        let dim = GraphicsContext.Shading.color(Color.black.opacity(0.58))
        let grid = GraphicsContext.Shading.color(Color.white.opacity(0.5))
        let outline = GraphicsContext.Shading.color(Color.white)
        context.fill(shade, with: dim, style: FillStyle(eoFill: true))

        var guides = Path()
        let thirds: [CGFloat] = [1.0 / 3.0, 2.0 / 3.0]
        for n in thirds {
            let x = box.minX + n * box.width
            let y = box.minY + n * box.height
            guides.move(to: CGPoint(x: x, y: box.minY))
            guides.addLine(to: CGPoint(x: x, y: box.maxY))
            guides.move(to: CGPoint(x: box.minX, y: y))
            guides.addLine(to: CGPoint(x: box.maxX, y: y))
        }
        context.stroke(guides, with: grid, lineWidth: 0.75)
        context.stroke(Path(box), with: outline, lineWidth: 1.5)

        let length: CGFloat = min(19, max(4, min(box.width, box.height) / 3))
        let stroke = StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
        for corner in corners {
            let p = location(corner, box: box)
            let left = corner == .topLeft || corner == .bottomLeft
            let top = corner == .topLeft || corner == .topRight
            let dx: CGFloat = left ? length : -length
            let dy: CGFloat = top ? length : -length
            var path = Path()
            path.move(to: CGPoint(x: p.x + dx, y: p.y))
            path.addLine(to: p)
            path.addLine(to: CGPoint(x: p.x, y: p.y + dy))
            context.stroke(path, with: outline, style: stroke)
        }
    }

    private func nudge(_ handle: PhotoEdit.CropHandle, _ x: Double, _ y: Double) {
        session.change { $0.edit.adjustCrop(handle, dx: x, dy: y, width: original.width, height: original.height) }
    }

    private func location(_ handle: PhotoEdit.CropHandle, box: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: CGPoint(x: box.minX, y: box.minY)
        case .topRight: CGPoint(x: box.maxX, y: box.minY)
        case .bottomLeft: CGPoint(x: box.minX, y: box.maxY)
        case .bottomRight: CGPoint(x: box.maxX, y: box.maxY)
        case .move: CGPoint(x: box.midX, y: box.midY)
        }
    }

    private func hit(_ p: CGPoint, box: CGRect) -> PhotoEdit.CropHandle? {
        let nearby = corners.compactMap { corner -> (PhotoEdit.CropHandle, CGFloat)? in
            let point = location(corner, box: box)
            let dx = abs(p.x - point.x), dy = abs(p.y - point.y)
            return dx <= 22 && dy <= 22 ? (corner, hypot(dx, dy)) : nil
        }
        if let nearest = nearby.min(by: { $0.1 < $1.1 }) { return nearest.0 }
        return box.contains(p) ? .move : nil
    }
}
