import SwiftUI
import EditingCore

enum StudioTool: String, CaseIterable {
    case cutout = "Cutout", markup = "Markup", looks = "Looks", adjust = "Adjust", crop = "Crop"

    var icon: String {
        switch self {
        case .cutout: "person.crop.rectangle"
        case .markup: "pencil.and.outline"
        case .looks: "camera.filters"
        case .adjust: "slider.horizontal.3"
        case .crop: "crop.rotate"
        }
    }
}

enum StudioBrush: String, CaseIterable {
    case select = "Magnet", erase = "Erase", restore = "Restore", background = "Background"
    var isMaskBrush: Bool { self == .erase || self == .restore }
}

struct TransparencyGrid: View {
    var body: some View {
        Canvas { context, size in
            let side: CGFloat = 12
            guard size.width.isFinite,size.height.isFinite,size.width>0,size.height>0 else {return}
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
    @Binding var viewport: PlayerViewportZoom
    let tool: StudioTool
    let brush: StudioBrush
    let brushSize: Double
    let comparing: Bool
    let inspectionOnly: Bool
    @State private var trail: [CGPoint] = []
    @State private var editRecipe: StudioRecipe?
    @State private var editSource: UUID?
    @State private var editStart: CGPoint?
    @State private var panStart: (point:CGPoint,viewport:PlayerViewportZoom)?

    private var canEdit:Bool {
        !inspectionOnly && !comparing && tool == .cutout && brush != .background &&
            session.busy == nil && !session.rendering && !session.previewFailed
    }

    var body: some View {
        GeometryReader { space in
            if tool == .crop, !comparing, !inspectionOnly, let original = session.original {
                // Crop handles retain their independent four-contact solver.
                PhotoCropCanvas(session: session, original: original)
            } else if let original = session.original, let image = comparing ? session.original : session.preview {
                let media=CGSize(width:image.width,height:image.height)
                let rect=viewport.imageRect(media:media,viewport:space.size)
                let size=rect.size
                ZStack {
                    ZStack {
                        Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        if !comparing, !inspectionOnly {
                            if tool == .cutout, brush.isMaskBrush { paintedTrail(size) }
                            if tool == .cutout, let frame = session.maskReveal {
                                MaskRevealOverlay(frame: frame, finished: session.finishReveal)
                            }
                        }
                    }
                    .frame(width:size.width,height:size.height)
                    .clipped()
                    .overlay {
                        if let tip=trail.last,brush.isMaskBrush,tool == .cutout,!comparing,!inspectionOnly {
                            loupe(image,size:size,tip:tip).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .position(x:rect.midX,y:rect.midY)
                }
                .frame(width:space.size.width,height:space.size.height)
                .clipped()
                .contentShape(Rectangle())
                .overlay {
                    RetouchTouchSurface { event in
                        interaction(event,media:media,area:space.size,original:original)
                    }
                }
                .onChange(of:space.size) {_,_ in cancelInteraction()}
                .accessibilityElement(children:.ignore)
                .accessibilityLabel(Text(LocalizedStringKey(comparing ? "Original photo" : "Photo preview")))
                .accessibilityIdentifier("photo.preview.inspection")
                .accessibilityValue(Text(verbatim:"\(viewport.scale);\(viewport.focusX);\(viewport.focusY)"))
                .accessibilityHint("Pinch to magnify the preview. Drag with two fingers to move the enlarged photo.")
                .accessibilityAction(named:Text("Fit photo")) {cancelInteraction();viewport=PlayerViewportZoom()}
            }
        }
        .onChange(of:tool) {_,_ in cancelInteraction()}
        .onChange(of:brush) {_,_ in cancelInteraction()}
        .onChange(of:comparing) {_,_ in cancelInteraction()}
        .onChange(of:inspectionOnly) {_,_ in cancelInteraction()}
        .onChange(of:session.recipe) {_,_ in cancelInteraction()}
        .onChange(of:session.photoSourceIdentity) {_,_ in cancelInteraction()}
        .onDisappear {cancelInteraction()}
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
            Circle().stroke(brush == .erase ? Color.pink : EditorPalette.classic.mint, lineWidth: 2)
                .frame(width: diameter * factor, height: diameter * factor)
            Circle().fill(.white).frame(width: 3, height: 3)
        }
        .frame(width: side, height: side)
        .clipShape(Circle()).overlay { Circle().strokeBorder(.white, lineWidth: 2) }
        .shadow(radius: 6)
        .position(x: tip.x > size.width / 2 ? side / 2 : size.width - side / 2, y: side / 2)
    }

    private func paintedTrail(_ size: CGSize) -> some View {
        let diameter = brushSize * min(size.width, size.height)
        return Canvas { context, _ in
            guard let first = trail.first, let last = trail.last else { return }
            var path = Path()
            path.move(to: first)
            for point in trail.dropFirst() { path.addLine(to: point) }
            let color = brush == .erase ? Color.pink : EditorPalette.classic.mint
            context.stroke(path, with: .color(color.opacity(0.65)),
                           style: StrokeStyle(lineWidth: diameter, lineCap: .round, lineJoin: .round))
            let rect = CGRect(x: last.x - diameter/2, y: last.y - diameter/2, width: diameter, height: diameter)
            context.stroke(Path(ellipseIn: rect), with: .color(.white), lineWidth: 1.5)
        }
    }

    private func cancelInteraction() {
        // Only this surface's uncommitted touch belongs here. A slider may
        // still own StudioSession's grouped undo gesture during a render.
        trail=[];editRecipe=nil;editSource=nil;editStart=nil;panStart=nil
    }

    private func interaction(_ event:RetouchTouchSurface.Event,media:CGSize,area:CGSize,original:CGImage) {
        let rect=viewport.imageRect(media:media,viewport:area)
        func local(_ point:CGPoint)->CGPoint? {
            guard viewport.normalizedImagePoint(at:point,media:media,viewport:area) != nil else {return nil}
            return CGPoint(x:point.x-rect.minX,y:point.y-rect.minY)
        }
        var shown=viewport.displayed(media:media,viewport:area)
        switch event {
        case .cancelled:cancelInteraction()
        case .magnify(let factor,let anchor):
            cancelInteraction()
            guard area.width>0,area.height>0 else {return}
            let prior=shown
            shown.magnify(from:prior,by:CGFloat(factor),anchor:CGPoint(x:anchor.x/area.width,y:anchor.y/area.height),
                          media:media,viewport:area)
            viewport=shown
        case .pan(let delta):
            cancelInteraction()
            let prior=shown
            shown.pan(from:prior,translation:CGSize(width:delta.x,height:delta.y),media:media,viewport:area)
            viewport=shown
        case .began(let location):
            cancelInteraction()
            if canEdit,let point=local(location) {
                editStart=location;editRecipe=session.recipe;editSource=session.photoSourceIdentity
                if brush.isMaskBrush {trail=[point]}
            } else if !canEdit,viewport.scale>1 {
                panStart=(location,shown)
            }
        case .moved(let location):
            if let pan=panStart {
                var next=pan.viewport
                next.pan(from:pan.viewport,translation:CGSize(width:location.x-pan.point.x,height:location.y-pan.point.y),media:media,viewport:area)
                viewport=next;return
            }
            guard canEdit, editRecipe==session.recipe, editSource==session.photoSourceIdentity,
                  brush.isMaskBrush,let point=local(location) else {return}
            if let last=trail.last,hypot(last.x-point.x,last.y-point.y)<1 {return}
            if trail.count<4096 {trail.append(point)}
        case .ended(let location):
            defer {cancelInteraction()}
            guard canEdit, let start=editStart,let recipe=editRecipe,recipe==session.recipe,
                  editSource==session.photoSourceIdentity,rect.width>0,rect.height>0 else {return}
            let width=original.width,height=original.height,edit=recipe.edit
            func source(_ point:CGPoint)->CGPoint? {
                guard let p=edit.sourcePoint(x:point.x/rect.width,y:point.y/rect.height,width:width,height:height) else {return nil}
                return CGPoint(x:p.x,y:p.y)
            }
            if brush == .select {
                if hypot(location.x-start.x,location.y-start.y)<12,let p=local(start),let point=source(p) {session.select(point)}
            } else if brush.isMaskBrush,let crop=edit.cropRect(width:width,height:height) {
                let end=local(location)
                let points=(trail+(end.map{[$0]} ?? [])).compactMap(source)
                guard !points.isEmpty else {return}
                let fraction=Double(min(crop.width,crop.height))/Double(min(width,height))
                session.draw(MaskStroke(points:points,diameter:brushSize*fraction,restore:brush == .restore))
            }
        }
    }

}
