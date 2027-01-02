import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import EditingCore

/// The crop viewport always displays the *uncropped* oriented original.
/// A drag only redraws the lightweight overlay; the renderer/history receive
/// one final normalized edit, not a series of decoded images.
struct PhotoCropCanvas: View {
    @ObservedObject var session: StudioSession
    let original: CGImage
    var body: some View {
        PhotoCropFrameCanvas(edit: session.edit, original: original, snapTarget:session.borderCandidate) { value in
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
    var snapTarget: UnitRegion? = nil
    let onCommit: (PhotoEdit) -> Void
    @State private var draft: PhotoEdit?
    private let corners: [PhotoEdit.CropHandle] = [.topLeft, .topRight, .bottomLeft, .bottomRight]

    var body: some View {
        GeometryReader { proxy in
            viewport(edit: draft ?? edit, available: proxy.size)
        }
        .onChange(of: edit) { _, _ in draft = nil }
        .onChange(of: ObjectIdentifier(original)) { _, _ in draft = nil }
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
            photo(edit: edit, size: size, frame: frame, rotated: rotated)
            Canvas { context, _ in
                drawGuides(context: context, frame: frame, box: box, edit:edit)
            }.allowsHitTesting(false)
        }
        .frame(width: available.width, height: available.height)
        .overlay {
            CropTouchLayer(edit: self.edit, source: ObjectIdentifier(original), frame: frame,
                           sourceWidth: sourceSize?.width ?? original.width,
                           sourceHeight: sourceSize?.height ?? original.height, snapTarget:snapTarget,
                           preview: { draft = $0 }, commit: { value in
                               draft = nil
                               if value != self.edit { onCommit(value) }
                           })
                .accessibilityHidden(true)
        }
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
            .accessibilityIdentifier("photo.crop.frame")
            .accessibilityValue(Text(cropDescription(edit)))
            .accessibilityHint("Drag one or several corners together. Drag inside with one finger to move the frame.")
            .accessibilityActions {
                ForEach(Self.nudges.indices, id: \.self) { index in
                    let action = Self.nudges[index]
                    Button(action.title) { nudge(action.handle, action.x, action.y) }
                }
            }
    }

    private func cropDescription(_ edit: PhotoEdit) -> String {
        guard let rect = edit.cropRect(width: sourceSize?.width ?? original.width,
                                      height: sourceSize?.height ?? original.height) else { return "" }
        return "\(rect.x),\(rect.y),\(rect.width),\(rect.height)"
    }

    // Keep the immediate-mode drawing outside the SwiftUI result-builder.
    // Explicit scalar and shading types also bound overload resolution in Xcode.
    private func drawGuides(context: GraphicsContext, frame: CGRect, box: CGRect, edit:PhotoEdit) {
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
        if let snapTarget {
            var target=edit
            target.setUprightFreeCrop(snapTarget)
            if let guide=target.cropRegion(width:sourceSize?.width ?? original.width,height:sourceSize?.height ?? original.height) {
                var marks=Path()
                for x in [guide.x,guide.x+guide.width] where x>0.001 && x<0.999 {
                    let p=frame.minX+CGFloat(x)*frame.width
                    marks.move(to:CGPoint(x:p,y:frame.minY));marks.addLine(to:CGPoint(x:p,y:frame.maxY))
                }
                for y in [guide.y,guide.y+guide.height] where y>0.001 && y<0.999 {
                    let p=frame.minY+CGFloat(y)*frame.height
                    marks.move(to:CGPoint(x:frame.minX,y:p));marks.addLine(to:CGPoint(x:frame.maxX,y:p))
                }
                context.stroke(marks,with:.color(.mint),style:StrokeStyle(lineWidth:1,dash:[4,4]))
            }
        }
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

}

/// This transparent native surface claims only the crop rectangle and corner
/// hit areas. The enclosing inspector remains scrollable outside them.
private struct CropTouchLayer: UIViewRepresentable {
    let edit: PhotoEdit
    let source: ObjectIdentifier
    let frame: CGRect
    let sourceWidth: Int
    let sourceHeight: Int
    let snapTarget: UnitRegion?
    let preview: (PhotoEdit?) -> Void
    let commit: (PhotoEdit) -> Void

    func makeUIView(context: Context) -> CropTouchView { CropTouchView(frame: .zero) }
    func updateUIView(_ uiView: CropTouchView, context: Context) {
        uiView.configure(edit: edit, source: source, frame: frame, width: sourceWidth,
                         height: sourceHeight, snapTarget:snapTarget, preview: preview, commit: commit)
    }
    static func dismantleUIView(_ uiView: CropTouchView, coordinator: ()) {
        uiView.cancelSilently()
    }
}

private final class CropTouchView: UIView {
    struct Geometry: Equatable {
        let source: ObjectIdentifier
        let frame: CGRect
        let width: Int
        let height: Int
    }
    private var geometry: Geometry?
    private var committed = PhotoEdit()
    private var pending: PhotoEdit?
    private(set) var snapTarget: UnitRegion?
    private var preview: (PhotoEdit?) -> Void = { _ in }
    private var commit: (PhotoEdit) -> Void = { _ in }
    private lazy var interaction = CropContactRecognizer(surface: self)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        isAccessibilityElement = false
        addGestureRecognizer(interaction)
    }
    required init?(coder: NSCoder) { return nil }

    func configure(edit: PhotoEdit, source: ObjectIdentifier, frame: CGRect, width: Int, height: Int,
                   snapTarget:UnitRegion?, preview: @escaping (PhotoEdit?) -> Void, commit: @escaping (PhotoEdit) -> Void) {
        let next = Geometry(source: source, frame: frame, width: width, height: height)
        let invalid = geometry != next || committed != edit
        if invalid {
            let hadDraft = pending != nil
            cancelSilently()
            if hadDraft {
                // A geometry change may arrive inside updateUIView. Clear
                // SwiftUI state after that update, never re-enter it.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.geometry == next, self.committed == edit, self.pending == nil else { return }
                    self.preview(nil)
                }
            }
        }
        geometry = next; committed = edit; self.snapTarget=snapTarget
        self.preview = preview; self.commit = commit
    }

    var current: PhotoEdit { pending ?? committed }
    var dimensions: (Int, Int)? { geometry.map { ($0.width, $0.height) } }
    var displayFrame: CGRect { geometry?.frame ?? .zero }

    func box(for edit: PhotoEdit) -> CGRect? {
        guard let geometry, geometry.frame.width > 0, geometry.frame.height > 0,
              let r = edit.cropRegion(width: geometry.width, height: geometry.height) else { return nil }
        return CGRect(x: geometry.frame.minX + CGFloat(r.x) * geometry.frame.width,
                      y: geometry.frame.minY + CGFloat(r.y) * geometry.frame.height,
                      width: CGFloat(r.width) * geometry.frame.width,
                      height: CGFloat(r.height) * geometry.frame.height)
    }

    func corner(at point: CGPoint, excluding: [PhotoEdit.CropHandle]) -> PhotoEdit.CropHandle? {
        guard let box = box(for: current) else { return nil }
        let corners: [(PhotoEdit.CropHandle, CGPoint)] = [
            (.topLeft, CGPoint(x: box.minX, y: box.minY)),
            (.topRight, CGPoint(x: box.maxX, y: box.minY)),
            (.bottomLeft, CGPoint(x: box.minX, y: box.maxY)),
            (.bottomRight, CGPoint(x: box.maxX, y: box.maxY))
        ]
        return corners.compactMap { handle, position -> (PhotoEdit.CropHandle, CGFloat)? in
            guard !excluding.contains(handle), abs(point.x-position.x) <= 22,
                  abs(point.y-position.y) <= 22 else { return nil }
            return (handle, hypot(point.x-position.x, point.y-position.y))
        }.min { $0.1 < $1.1 }?.0
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard bounds.contains(point), let box = box(for: current) else { return false }
        return box.contains(point) || corner(at: point, excluding: []) != nil
    }

    func update(_ value: PhotoEdit) {
        guard value != current else { return }
        pending = value
        preview(value)
    }

    func finish() {
        let result = pending
        pending = nil
        if let result, result != committed { commit(result) }
        else { preview(nil) }
    }
    func cancel() { pending = nil; preview(nil) }
    func cancelSilently() {
        pending = nil
        interaction.invalidate()
    }
}

/// A crop-owned direct gesture admits up to four distinct corner contacts.
/// It rebases on contact joins/leaves, and commits only at the final lift.
private final class CropContactRecognizer: UIGestureRecognizer {
    private struct Contact {
        let handle: PhotoEdit.CropHandle
        var start: CGPoint
        var current: CGPoint
    }
    private weak var surface: CropTouchView?
    private var contacts: [ObjectIdentifier: Contact] = [:]
    private var baseline: PhotoEdit?
    private var snapTarget:UnitRegion?

    init(surface: CropTouchView) {
        self.surface = surface
        super.init(target: nil, action: nil)
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }
    private func rebase() {
        baseline = surface?.current
        snapTarget = surface?.snapTarget
        for key in Array(contacts.keys) {
            if var contact = contacts[key] {
                contact.start = contact.current
                contacts[key] = contact
            }
        }
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let surface else { state = .failed; return }
        if contacts.count >= 4 || contacts.values.contains(where: { $0.handle == .move }) { return }
        let candidates = touches.map { ($0, $0.location(in: surface)) }.sorted {
            if $0.1.y == $1.1.y { return $0.1.x < $1.1.x }
            return $0.1.y < $1.1.y
        }
        var accepted = false
        // Corners take priority if several fingers land together.
        for (touch, point) in candidates where contacts.count < 4 {
            guard let handle = surface.corner(at: point, excluding: contacts.values.map(\.handle)) else { continue }
            if !accepted { rebase() }
            contacts[ObjectIdentifier(touch)] = Contact(handle: handle, start: point, current: point)
            accepted = true
        }
        if contacts.isEmpty, let (touch, point) = candidates.first(where: { surface.box(for: surface.current)?.contains($0.1) == true }) {
            rebase()
            contacts[ObjectIdentifier(touch)] = Contact(handle: .move, start: point, current: point)
            accepted = true
        }
        if accepted && state == .possible { state = .began }
        else if !accepted && contacts.isEmpty { state = .failed }
    }
    private func applyPositions(_ touches: Set<UITouch>) {
        guard let surface, let baseline, let (w,h) = surface.dimensions,
              surface.displayFrame.width > 0, surface.displayFrame.height > 0 else { return }
        for touch in touches {
            let key = ObjectIdentifier(touch)
            if var contact = contacts[key] {
                contact.current = touch.location(in: surface)
                contacts[key] = contact
            }
        }
        let deltas = contacts.values.map { contact in
            PhotoEdit.CropContactDelta(handle: contact.handle,
                dx: Double((contact.current.x-contact.start.x)/surface.displayFrame.width),
                dy: Double((contact.current.y-contact.start.y)/surface.displayFrame.height))
        }
        var next = baseline
        next.adjustCrop(contacts: deltas, width: w, height: h)
        next.snapCrop(contacts:deltas,width:w,height:h,detected:snapTarget,
                      toleranceX:Double(9/surface.displayFrame.width),
                      toleranceY:Double(9/surface.displayFrame.height))
        surface.update(next)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !contacts.isEmpty else { return }
        applyPositions(touches)
        state = .changed
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !contacts.isEmpty else { return }
        applyPositions(touches)
        for touch in touches { contacts.removeValue(forKey: ObjectIdentifier(touch)) }
        if contacts.isEmpty {
            surface?.finish()
            state = .ended
        } else { rebase(); state = .changed }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        surface?.cancel()
        contacts.removeAll(); baseline = nil
        state = .cancelled
    }
    func invalidate() {
        contacts.removeAll(); baseline = nil
        if state == .began || state == .changed { state = .cancelled }
    }
    override func reset() {
        if !contacts.isEmpty { surface?.cancel() }
        super.reset(); contacts.removeAll(); baseline = nil
    }
}
