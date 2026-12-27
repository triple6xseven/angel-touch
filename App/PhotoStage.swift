import SwiftUI
import EditingCore

enum StudioTool: String, CaseIterable {
    case cutout = "Cutout", looks = "Looks", adjust = "Adjust", crop = "Crop"

    var icon: String {
        switch self {
        case .cutout: "person.crop.rectangle"
        case .looks: "camera.filters"
        case .adjust: "slider.horizontal.3"
        case .crop: "crop.rotate"
        }
    }
}

enum StudioBrush: String, CaseIterable {
    case select = "Magnet", erase = "Erase", restore = "Restore"
}

struct TransparencyGrid: View {
    var body: some View {
        Canvas { context, size in
            let side: CGFloat = 12
            var squares = Path()
            for row in 0...Int(size.height / side) {
                for col in 0...Int(size.width / side) where (row + col).isMultiple(of: 2) {
                    squares.addRect(CGRect(x: CGFloat(col) * side, y: CGFloat(row) * side, width: side, height: side))
                }
            }
            context.fill(squares, with: .color(.white.opacity(0.10)))
        }.background(Color(white: 0.19)).accessibilityHidden(true)
    }
}

struct PhotoStage: View {
    @ObservedObject var session: StudioSession
    let tool: StudioTool
    let brush: StudioBrush
    let brushSize: Double
    let comparing: Bool
    @State private var trail: [CGPoint] = []

    var body: some View {
        GeometryReader { space in
            if let original = session.original, let image = comparing ? session.original : session.preview {
                let w = CGFloat(image.width), h = CGFloat(image.height)
                let scale = min(space.size.width / w, space.size.height / h)
                let size = CGSize(width: w * scale, height: h * scale)
                ZStack {
                    TransparencyGrid()
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    if !comparing {
                        if tool == .crop { guides(size) }
                        if tool == .cutout, brush != .select { paintedTrail(size) }
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .overlay {
                    if let tip = trail.last, brush != .select, tool == .cutout, !comparing {
                        loupe(image, size: size, tip: tip)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
                .gesture(interaction(size, original: original), isEnabled: !comparing &&
                         (tool == .crop || (tool == .cutout && !session.rendering && !session.previewFailed)))
                .position(x: space.size.width / 2, y: space.size.height / 2)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(LocalizedStringKey(comparing ? "Original photo" : "Photo preview")))
            }
        }
        .onChange(of: tool) { _, _ in trail = []; session.endGesture() }
        .onChange(of: brush) { _, _ in trail = [] }
    }

    /// Keep a magnified view of the edge opposite the fingertip. Both the
    /// image and the diameter indicator have the same magnification.
    private func loupe(_ image: CGImage, size: CGSize, tip: CGPoint) -> some View {
        let side = min(116, size.width * 0.46, size.height * 0.55)
        let diameter = brushSize * min(size.width, size.height)
        let factor = max(1, min(3, side * 0.84 / max(1, diameter)))
        return ZStack {
            TransparencyGrid()
            Image(decorative: image, scale: 1).resizable()
                .frame(width: size.width * factor, height: size.height * factor)
                .offset(x: (size.width / 2 - tip.x) * factor, y: (size.height / 2 - tip.y) * factor)
            Circle().stroke(brush == .erase ? Color.pink : EditorPalette.mint, lineWidth: 2)
                .frame(width: diameter * factor, height: diameter * factor)
            Circle().fill(.white).frame(width: 3, height: 3)
        }
        .frame(width: side, height: side)
        .clipShape(Circle()).overlay { Circle().strokeBorder(.white, lineWidth: 2) }
        .shadow(radius: 6)
        .position(x: tip.x > size.width / 2 ? side / 2 : size.width - side / 2, y: side / 2)
    }

    private func guides(_ size: CGSize) -> some View {
        Path { path in
            for ratio: CGFloat in [1.0 / 3, 2.0 / 3] {
                path.move(to: CGPoint(x: ratio * size.width, y: 0))
                path.addLine(to: CGPoint(x: ratio * size.width, y: size.height))
                path.move(to: CGPoint(x: 0, y: ratio * size.height))
                path.addLine(to: CGPoint(x: size.width, y: ratio * size.height))
            }
        }.stroke(.white.opacity(0.55), lineWidth: 0.75).border(.white.opacity(0.7))
    }

    private func paintedTrail(_ size: CGSize) -> some View {
        let diameter = brushSize * min(size.width, size.height)
        return Canvas { context, _ in
            guard let first = trail.first, let last = trail.last else { return }
            var path = Path()
            path.move(to: first)
            for point in trail.dropFirst() { path.addLine(to: point) }
            let color = brush == .erase ? Color.pink : EditorPalette.mint
            context.stroke(path, with: .color(color.opacity(0.65)),
                           style: StrokeStyle(lineWidth: diameter, lineCap: .round, lineJoin: .round))
            let rect = CGRect(x: last.x - diameter/2, y: last.y - diameter/2, width: diameter, height: diameter)
            context.stroke(Path(ellipseIn: rect), with: .color(.white), lineWidth: 1.5)
        }
    }

    private func interaction(_ size: CGSize, original: CGImage) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                guard size.width > 0, size.height > 0 else { return }
                if tool == .crop {
                    session.pan(CGSize(width: value.translation.width / size.width,
                                       height: value.translation.height / size.height))
                } else if brush != .select {
                    if let p = trail.last, hypot(value.location.x - p.x, value.location.y - p.y) < 1 { return }
                    if trail.count < 4096 { trail.append(value.location) }
                }
            }
            .onEnded { value in
                defer { trail = []; session.endGesture() }
                guard tool == .cutout, size.width > 0, size.height > 0 else { return }
                let width = original.width, height = original.height
                let edit = session.edit
                func source(_ point: CGPoint) -> CGPoint? {
                    let x = min(1, max(0, point.x / size.width)), y = min(1, max(0, point.y / size.height))
                    guard let p = edit.sourcePoint(x: x, y: y, width: width, height: height) else { return nil }
                    return CGPoint(x: p.x, y: p.y)
                }
                if brush == .select {
                    if hypot(value.translation.width, value.translation.height) < 12,
                       let point = source(value.startLocation) { session.select(point) }
                } else if let rect = edit.cropRect(width: width, height: height) {
                    let fraction = Double(min(rect.width, rect.height)) / Double(min(width, height))
                    let points = (trail + [value.location]).compactMap(source)
                    guard !points.isEmpty else { return }
                    session.draw(MaskStroke(points: points, diameter: brushSize * fraction, restore: brush == .restore))
                }
            }
    }
}
