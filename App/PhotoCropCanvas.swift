import SwiftUI
import EditingCore

/// The crop viewport always displays the *uncropped* oriented original.
/// A drag only redraws the lightweight overlay; the renderer/history receive
/// one final normalized edit, not a series of decoded images.
struct PhotoCropCanvas: View {
    @ObservedObject var session: StudioSession
    let original: CGImage
    var body: some View {
        PhotoCropFrameCanvas(edit: session.edit, original: original) { value in
            session.change { $0.edit = value }
        }
    }
}

/// Shared free-crop surface. The caller owns the editable document and can
/// stage corrections without committing a Photo Studio effect history.
struct PhotoCropFrameCanvas: View {
    let edit: PhotoEdit
    let original: CGImage
    var sourceSize: EditingSize? = nil
    let onCommit: (PhotoEdit) -> Void
    @State private var draft: PhotoEdit?
    @State private var base: PhotoEdit?
    @State private var handle: PhotoEdit.CropHandle?
    @State private var dragSize: CGSize?
    @State private var invalidatedDrag = false

    private let corners: [PhotoEdit.CropHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]

    var body: some View {
        GeometryReader { proxy in
            viewport(edit: draft ?? edit, available: proxy.size)
        }
        .onChange(of: edit) { _, value in
            if let base, value != base { draft = nil; self.base = nil; handle = nil; invalidatedDrag = true }
        }
    }

    @ViewBuilder
    private func viewport(edit: PhotoEdit, available: CGSize) -> some View {
        let rotated = !edit.normalized.quarterTurns.isMultiple(of: 2)
        let w = CGFloat(rotated ? original.height : original.width)
        let h = CGFloat(rotated ? original.width : original.height)
        let scale = min(max(1, available.width - 18) / w, max(1, available.height - 18) / h)
        let size = CGSize(width: w * scale, height: h * scale)
        let frame = CGRect(x: (available.width - size.width) / 2,
                           y: (available.height - size.height) / 2,
                           width: size.width, height: size.height)
        if let region = edit.cropRegion(width: sourceSize?.width ?? original.width, height: sourceSize?.height ?? original.height) {
            let box = CGRect(x: frame.minX + CGFloat(region.x) * size.width,
                             y: frame.minY + CGFloat(region.y) * size.height,
                             width: CGFloat(region.width) * size.width,
                             height: CGFloat(region.height) * size.height)
            accessibleSurface(edit: edit, available: available, size: size, frame: frame, box: box,
                              rotated: rotated)
        }
    }

    private func photo(edit: PhotoEdit, size: CGSize, frame: CGRect, rotated: Bool) -> some View {
        let width: CGFloat = rotated ? size.height : size.width
        let height: CGFloat = rotated ? size.width : size.height
        let angle = Angle.degrees(Double(edit.normalized.quarterTurns) * 90)
        let mirror: CGFloat = edit.mirrored ? -1 : 1
        return Image(decorative: original, scale: 1)
            .resizable().interpolation(.high)
            .frame(width: width, height: height)
            .rotationEffect(angle)
            .scaleEffect(x: mirror, y: 1)
            .position(x: frame.midX, y: frame.midY)
    }

    private func surface(edit: PhotoEdit, available: CGSize, size: CGSize, frame: CGRect,
                         box: CGRect, rotated: Bool) -> some View {
        ZStack {
            TransparencyGrid()
                .frame(width: size.width, height: size.height)
                .position(x: frame.midX, y: frame.midY)
            photo(edit: edit, size: size, frame: frame, rotated: rotated)
            Canvas { context, _ in
                drawGuides(context: context, frame: frame, box: box)
            }.allowsHitTesting(false)
        }
        .frame(width: available.width, height: available.height)
        .contentShape(Rectangle())
        .gesture(cropDrag(size: size, box: box))
    }

    private func cropDrag(size: CGSize, box: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .local)
            .onChanged { value in updateDrag(value, size: size, box: box) }
            .onEnded { _ in finishDrag() }
    }

    private func updateDrag(_ value: DragGesture.Value, size: CGSize, box: CGRect) {
        guard !invalidatedDrag else { return }
        if base == nil {
            base = edit
            dragSize = size
            handle = hit(value.startLocation, box: box)
        }
        // A task bar appearing/disappearing or a device rotation
        // must not change the ruler beneath a held thumb.
        guard let dragSize, dragSize == size else {
            draft = nil; base = nil; handle = nil; invalidatedDrag = true; return
        }
        guard var edit = base, let handle else { return }
        let dx = Double(value.translation.width / dragSize.width)
        let dy = Double(value.translation.height / dragSize.height)
        edit.adjustCrop(handle, dx: dx, dy: dy, width: sourceSize?.width ?? original.width, height: sourceSize?.height ?? original.height)
        draft = edit
    }

    private func finishDrag() {
        defer { draft = nil; base = nil; handle = nil; dragSize = nil; invalidatedDrag = false }
        guard let base, let draft, edit == base else { return }
        onCommit(draft)
    }

    private struct Nudge {
        let title: LocalizedStringKey
        let handle: PhotoEdit.CropHandle
        let x: Double
        let y: Double
        init(_ title: LocalizedStringKey, _ handle: PhotoEdit.CropHandle, _ x: Double, _ y: Double) {
            self.title = title; self.handle = handle; self.x = x; self.y = y
        }
    }

    private static let nudges: [Nudge] = [
        Nudge("Move top-left inward", .topLeft, 0.02, 0.02),
        Nudge("Move top-left outward", .topLeft, -0.02, -0.02),
        Nudge("Move top-right inward", .topRight, -0.02, 0.02),
        Nudge("Move top-right outward", .topRight, 0.02, -0.02),
        Nudge("Move bottom-left inward", .bottomLeft, 0.02, -0.02),
        Nudge("Move bottom-left outward", .bottomLeft, -0.02, 0.02),
        Nudge("Move bottom-right inward", .bottomRight, -0.02, -0.02),
        Nudge("Move bottom-right outward", .bottomRight, 0.02, 0.02),
        Nudge("Left edge inward", .topLeft, 0.02, 0),
        Nudge("Left edge outward", .topLeft, -0.02, 0),
        Nudge("Right edge inward", .topRight, -0.02, 0),
        Nudge("Right edge outward", .topRight, 0.02, 0),
        Nudge("Top edge inward", .topLeft, 0, 0.02),
        Nudge("Top edge outward", .topLeft, 0, -0.02),
        Nudge("Bottom edge inward", .bottomLeft, 0, -0.02),
        Nudge("Bottom edge outward", .bottomLeft, 0, 0.02)
    ]

    private func accessibleSurface(edit: PhotoEdit, available: CGSize, size: CGSize,
                                   frame: CGRect, box: CGRect, rotated: Bool) -> some View {
        surface(edit: edit, available: available, size: size, frame: frame, box: box, rotated: rotated)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Editable crop frame")
            .accessibilityHint("Drag a corner to resize freely; drag inside to move the frame.")
            .accessibilityActions {
                ForEach(Self.nudges.indices, id: \.self) { index in
                    let action = Self.nudges[index]
                    Button(action.title) { nudge(action.handle, action.x, action.y) }
                }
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
        var next = edit
        next.adjustCrop(handle, dx: x, dy: y, width: sourceSize?.width ?? original.width, height: sourceSize?.height ?? original.height)
        onCommit(next)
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
