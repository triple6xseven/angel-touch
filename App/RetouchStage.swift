// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

enum RetouchMode: String, CaseIterable {
    case automatic = "Auto", sample = "Sample", spot = "Spot", pan = "Pan"
}

/// Independent presentation mapping. Enlarging or dragging the viewport
/// never mutates the actual photo crop, zoom, recipe or history.
struct RetouchViewport {
    let area: CGRect
    let viewBounds: CGRect
    let pan: CGSize

    init(view: CGSize, image: CGSize, zoom: CGFloat, requestedPan: CGSize) {
        viewBounds = CGRect(origin: .zero, size: view)
        guard view.width > 0, view.height > 0, image.width > 0, image.height > 0 else {
            area = .zero
            pan = .zero
            return
        }
        let factor = min(view.width / image.width, view.height / image.height) * max(1, zoom)
        let size = CGSize(width: image.width * factor, height: image.height * factor)
        let x = max(0, (size.width - view.width) / 2)
        let y = max(0, (size.height - view.height) / 2)
        pan = CGSize(width: min(x, max(-x, requestedPan.width)), height: min(y, max(-y, requestedPan.height)))
        area = CGRect(x: (view.width - size.width) / 2 + pan.width,
                      y: (view.height - size.height) / 2 + pan.height, width: size.width, height: size.height)
    }

    /// Reject letterbox/outside taps rather than stamping the nearest edge.
    func rawSourcePoint(_ location: CGPoint, edit: PhotoEdit, source: CGSize) -> CGPoint? {
        guard !area.isEmpty, viewBounds.contains(location), location.x >= area.minX, location.x <= area.maxX,
              location.y >= area.minY, location.y <= area.maxY,
              let point = edit.sourcePoint(x: (location.x - area.minX) / area.width,
                                           y: (location.y - area.minY) / area.height,
                                           width: Int(source.width), height: Int(source.height)) else { return nil }
        return CGPoint(x: point.x, y: point.y)
    }

    func sourcePoint(_ location: CGPoint, edit: PhotoEdit, source: CGSize, pixels: CGSize) -> CGPoint? {
        rawSourcePoint(location, edit: edit, source: source).flatMap { RetouchSpot.snap($0, to: pixels) }
    }

    func displayPoint(_ point: CGPoint, edit: PhotoEdit, source: CGSize) -> CGPoint? {
        guard !area.isEmpty, let crop = edit.cropRect(width: Int(source.width), height: Int(source.height))
        else { return nil }
        let recipe = edit.normalized
        var u = point.x
        var v = point.y
        switch recipe.quarterTurns {
        case 1: (u, v) = (1 - v, u)
        case 2: (u, v) = (1 - u, 1 - v)
        case 3: (u, v) = (v, 1 - u)
        default: break
        }
        if recipe.mirrored { u = 1 - u }
        let rotated = !recipe.quarterTurns.isMultiple(of: 2)
        let x = u * (rotated ? source.height : source.width) - CGFloat(crop.x)
        let y = v * (rotated ? source.width : source.height) - CGFloat(crop.y)
        let local = CGPoint(x: x / CGFloat(crop.width), y: y / CGFloat(crop.height))
        guard (0...1).contains(local.x), (0...1).contains(local.y) else { return nil }
        return CGPoint(x: area.minX + local.x * area.width, y: area.minY + local.y * area.height)
    }
}

struct RetouchStage: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var session: StudioSession
    @Binding var mode: RetouchMode
    @Binding var donor: CGPoint?
    @Binding var zoom: Double
    @Binding var pan: CGSize
    @Binding var selection: UUID?
    let radius: Double
    let softness: Double
    let selectedRadius: Double
    let matchLighting: Bool
    let comparing: Bool
    @State private var displacement: CGSize = .zero
    @State private var tip: CGPoint?
    @State private var startPoint: CGPoint?
    @State private var movedFar = false
    @State private var trail = RetouchStroke()

    private var mutationBlocked: Bool {
        scenePhase != .active || comparing || session.busy != nil || session.rendering || session.previewFailed
    }

    var body: some View {
        GeometryReader { proxy in
            if let original = session.original, let image = (comparing ? session.retouchBefore : nil) ?? session.preview {
                let dimensions = CGSize(width: original.width, height: original.height)
                let viewport = RetouchViewport(view: proxy.size, image: CGSize(width: image.width, height: image.height),
                                               zoom: zoom, requestedPan: CGSize(width: pan.width + displacement.width,
                                                                                height: pan.height + displacement.height))
                let radiusInView = CGFloat(radius) * min(dimensions.width, dimensions.height) *
                    viewport.area.width / CGFloat(image.width)
                ZStack(alignment: .topLeading) {
                    ZStack {
                        Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    }
                    .frame(width: viewport.area.width, height: viewport.area.height)
                    .position(x: viewport.area.midX, y: viewport.area.midY)
                    if !comparing {
                        markers(viewport, dimensions: dimensions, radiusInView: radiusInView,
                                scale: viewport.area.width / CGFloat(image.width)).allowsHitTesting(false)
                    }
                    if trail.isFull {
                        Text("8 spots · lift to continue")
                            .font(.caption2.weight(.semibold))
                            .padding(6).background(.black.opacity(0.7), in: Capsule())
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(8).allowsHitTesting(false)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .contentShape(Rectangle())
                .overlay {
                    RetouchTouchSurface { event in
                        interaction(event, viewport: viewport, viewSize: proxy.size,
                                    imageSize: CGSize(width: image.width, height: image.height),
                                    dimensions: dimensions)
                    }
                }
                .onChange(of: mode) { _, _ in clearStroke() }
                .onChange(of: selection) { _, _ in clearStroke() }
                .onChange(of: comparing) { _, _ in clearStroke() }
                .onChange(of: radius) { _, _ in clearStroke() }
                .onChange(of: softness) { _, _ in clearStroke() }
                .onChange(of: matchLighting) { _, _ in clearStroke() }
                .onChange(of: mutationBlocked) { _, blocked in
                    if blocked && mode != .pan { clearStroke() }
                }
                .onChange(of: session.recipe) { _, _ in clearStroke() }
                .onDisappear { clearStroke() }
                .onChange(of: zoom) { _, value in
                    clearStroke()
                    pan = RetouchViewport(view: proxy.size, image: CGSize(width: image.width, height: image.height),
                                          zoom: value, requestedPan: pan).pan
                }
                .onChange(of: proxy.size) { _, value in
                    clearStroke()
                    pan = RetouchViewport(view: value, image: CGSize(width: image.width, height: image.height),
                                          zoom: zoom, requestedPan: pan).pan
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(comparing ? "Before retouch" : "Retouch photo")
                .accessibilityIdentifier("photo.retouch.inspection")
                .accessibilityValue(Text(verbatim:"\(zoom);\(pan.width);\(pan.height)"))
                .accessibilityHint("Tap or paint in Auto mode. Use Edit Spots to adjust individual spots. Pan moves the enlarged view.")
            }
        }
    }

    private func clearStroke() {
        trail = RetouchStroke()
        startPoint = nil
        movedFar = false
        tip = nil
        displacement = .zero
    }

    @ViewBuilder
    private func markers(_ viewport: RetouchViewport, dimensions: CGSize, radiusInView: CGFloat, scale: CGFloat) -> some View {
        if let selection {
            ForEach(session.recipe.retouches, id: \.id) { spot in
                if let p = viewport.displayPoint(spot.target, edit: session.edit, source: dimensions) {
                    let isSelected = spot.id == selection
                    let diameter = max(8, CGFloat(selectedRadius) * min(dimensions.width, dimensions.height) * scale * 2)
                    Circle().strokeBorder(isSelected ? Color.cyan : Color.white.opacity(0.65), lineWidth: 1.5)
                        .frame(width: isSelected ? diameter : 8, height: isSelected ? diameter : 8)
                        .position(p)
                }
            }
        } else {
            if mode != .automatic, let donor,
               let point = viewport.displayPoint(donor, edit: session.edit, source: dimensions) {
                Circle().strokeBorder(.cyan, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                    .frame(width: max(8, radiusInView * 2), height: max(8, radiusInView * 2))
                    .overlay { Image(systemName: "plus").font(.caption.bold()).foregroundStyle(.cyan) }
                    .position(point)
            }
            ForEach(Array(trail.points.enumerated()), id: \.offset) { _, point in
                if let p = viewport.displayPoint(point, edit: session.edit, source: dimensions) {
                    Circle().strokeBorder(Color.cyan.opacity(0.75), lineWidth: 1)
                        .frame(width: max(6, radiusInView * 2), height: max(6, radiusInView * 2))
                        .position(p)
                }
            }
            if let tip, mode != .pan {
                Circle().strokeBorder(.white, lineWidth: 1.5)
                    .frame(width: max(6, radiusInView * 2), height: max(6, radiusInView * 2))
                    .position(tip)
            }
        }
    }

    private func nearestSpot(_ point: CGPoint, viewport: RetouchViewport, dimensions: CGSize) -> UUID? {
        var best: (id: UUID, distance: CGFloat)?
        for spot in session.recipe.retouches {
            guard let p = viewport.displayPoint(spot.target, edit: session.edit, source: dimensions),
                  viewport.viewBounds.contains(p) else { continue }
            let distance = hypot(p.x-point.x, p.y-point.y)
            if distance <= 20 && distance <= (best?.distance ?? .infinity) { best = (spot.id, distance) }
        }
        return best?.id
    }

    private func interaction(_ event: RetouchTouchSurface.Event, viewport: RetouchViewport,
                             viewSize: CGSize, imageSize: CGSize, dimensions: CGSize) {
        func collect(_ location: CGPoint) {
            guard mode == .automatic, selection == nil, !mutationBlocked else { return }
            if let point = viewport.rawSourcePoint(location, edit: session.edit, source: dimensions) {
                trail.append(point, pixels: session.uprightPixels, radius: radius)
            } else {
                trail.breakSegment()
            }
        }
        switch event {
        case .magnify(let factor,let anchor):
            clearStroke()
            guard factor.isFinite,factor>0,viewSize.width>0,viewSize.height>0 else {return}
            let prior=max(1,zoom), next=min(5,max(1,prior*factor))
            let ratio=next/prior
            let x=anchor.x-viewSize.width/2,y=anchor.y-viewSize.height/2
            let requested=CGSize(width:(viewport.pan.width-x)*ratio+x,
                                 height:(viewport.pan.height-y)*ratio+y)
            zoom=next
            pan=RetouchViewport(view:viewSize,image:imageSize,zoom:next,requestedPan:requested).pan
        case .pan(let delta):
            clearStroke()
            pan=RetouchViewport(view:viewSize,image:imageSize,zoom:zoom,
                                requestedPan:CGSize(width:viewport.pan.width+delta.x,height:viewport.pan.height+delta.y)).pan
        case .cancelled:
            clearStroke()
        case .began(let location):
            clearStroke()
            // A touch begun while the prior sample/export/render is still
            // busy must not turn into a repair when it later becomes idle.
            guard mode == .pan || !mutationBlocked else { return }
            startPoint = location
            if mode != .pan { tip = location; collect(location) }
        case .moved(let location):
            guard let startPoint else { return }
            guard mode == .pan || !mutationBlocked else { clearStroke(); return }
            if hypot(location.x-startPoint.x, location.y-startPoint.y) >= 9 { movedFar = true }
            if mode == .pan {
                displacement = CGSize(width: location.x-startPoint.x, height: location.y-startPoint.y)
            } else {
                tip = location
                collect(location)
            }
        case .ended(let location):
            defer { clearStroke() }
            guard let startPoint else { return }
            let delta = CGSize(width: location.x-startPoint.x, height: location.y-startPoint.y)
            if mode == .pan {
                pan = RetouchViewport(view: viewSize, image: imageSize, zoom: zoom,
                    requestedPan: CGSize(width: pan.width + delta.width,
                                         height: pan.height + delta.height)).pan
                return
            }
            guard !mutationBlocked else { return }
            let isTap = !movedFar && hypot(delta.width, delta.height) < 9
            if selection != nil {
                if isTap { selection = nearestSpot(location, viewport: viewport, dimensions: dimensions) }
                return
            }
            if mode == .automatic {
                // Regular Auto taps always repair. Nearest-marker selection
                // is restricted to explicit Edit Spots mode, so adjacent
                // tiny blemishes are not swallowed by a 20pt hit tolerance.
                collect(location)
                session.autoRetouchBatch(targets: trail.points, radius: radius,
                                         softness: softness, matchLighting: matchLighting)
                return
            }
            guard isTap, let point = viewport.sourcePoint(location, edit: session.edit,
                                                           source: dimensions, pixels: session.uprightPixels) else { return }
            if mode == .sample || donor == nil {
                donor = point
                mode = .spot
            } else if let donor,
                      let spot = RetouchSpot(donor: donor, target: point, radius: radius, softness: softness) {
                session.retouch(spot)
            }
        }
    }
}

struct RetouchControls: View {
    @ObservedObject var session: StudioSession
    @Binding var mode: RetouchMode
    @Binding var donor: CGPoint?
    @Binding var zoom: Double
    @Binding var radius: Double
    @Binding var softness: Double
    @Binding var matchLighting: Bool
    @Binding var selection: UUID?
    @Binding var selectedRadius: Double
    @Binding var selectedSoftness: Double
    let comparing: Bool
    private enum Field: Equatable { case radius, softness }
    private struct Adjustment {
        let id: UUID
        let original: RetouchSpot
    }
    @State private var radiusAdjustment: Adjustment?
    @State private var softnessAdjustment: Adjustment?

    private var selectedIndex: Int? {
        guard let selection else { return nil }
        return session.recipe.retouches.firstIndex(where: { $0.id == selection })
    }
    private var mutationBlocked: Bool { comparing || session.rendering || session.previewFailed || session.busy != nil }
    private var editRadius: Binding<Double> { selection == nil ? $radius : $selectedRadius }
    private var editSoftness: Binding<Double> { selection == nil ? $softness : $selectedSoftness }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Retouch mode", selection: $mode) {
                ForEach(RetouchMode.allCases, id: \.self) { item in
                    Text(LocalizedStringKey(item.rawValue)).tag(item)
                }
            }.pickerStyle(.segmented)
            if let index = selectedIndex {
                Text("Adjust this spot. Auto checks a new donor when radius changes.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 4) {
                    Button { moveSelection(by: -1) } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }.disabled(index == 0).accessibilityLabel("Previous spot")
                    Text("\(index + 1) / \(session.recipe.retouches.count)")
                        .font(.caption.monospacedDigit())
                    Button { moveSelection(by: 1) } label: {
                        Image(systemName: "chevron.right").frame(width: 44, height: 44)
                    }.disabled(index + 1 >= session.recipe.retouches.count).accessibilityLabel("Next spot")
                    Spacer(minLength: 0)
                    Button { selection = nil } label: {
                        Image(systemName: "checkmark").frame(width: 44, height: 44)
                    }.accessibilityLabel("Finish editing spot")
                }.buttonStyle(.plain)
            } else {
                Text(LocalizedStringKey(mode == .pan ? "Drag the enlarged view without changing the crop."
                     : mode == .automatic ? "Tap or brush up to 8 spots. One stroke, one undo."
                     : donor == nil || mode == .sample ? "Tap nearby clean texture to sample it."
                     : "Tap each blemish to replace it with sampled texture. Choose Sample again to change texture."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("Samples always use the original photo, not replacement backgrounds or prior retouch spots.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Radius")
                Slider(value: editRadius, in: RetouchSpot.radiusRange) { finishAdjustment($0, field: .radius) }
                    .accessibilityLabel("Retouch radius")
                Text(editRadius.wrappedValue, format: .percent.precision(.fractionLength(1)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.disabled(selection != nil && mutationBlocked)
            HStack {
                Text("Softness")
                Slider(value: editSoftness, in: RetouchSpot.softnessRange) { finishAdjustment($0, field: .softness) }
                    .accessibilityLabel("Retouch softness")
                Text("\(Int((editSoftness.wrappedValue * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }.disabled(selection != nil && mutationBlocked)
            if mode == .automatic && selection == nil {
                Toggle("Match lighting", isOn: $matchLighting)
                    .font(.subheadline)
                    .accessibilityHint("Gently matches the sampled patch exposure when neighboring light is consistent.")
            }
            HStack {
                Text("View")
                Slider(value: $zoom, in: 1...5).accessibilityLabel("Preview magnification")
                Button("Fit") { zoom = 1 }.buttonStyle(.bordered)
            }
            HStack(spacing: 4) {
                Text("\(session.recipe.retouches.count) / \(RetouchSpot.limit) spots")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if let selection {
                    Button {
                        session.removeRetouch(id: selection)
                        self.selection = nil
                    } label: {
                        Image(systemName: "trash").frame(width: 44, height: 44)
                    }.disabled(mutationBlocked).accessibilityLabel("Delete selected retouch spot")
                } else {
                    Button { selection = session.recipe.retouches.last?.id } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                    }.disabled(session.recipe.retouches.isEmpty || mutationBlocked).accessibilityLabel("Edit retouch spots")
                    Button {
                        session.change { $0.retouches = [] }
                        donor = nil
                        mode = .automatic
                    } label: {
                        Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                    }.disabled(session.recipe.retouches.isEmpty || mutationBlocked).accessibilityLabel("Clear spots")
                }
            }.buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: selection) { _, _ in clearAdjustments() }
        .onChange(of: session.recipe) { _, _ in clearAdjustments() }
        .onChange(of: mutationBlocked) { _, blocked in
            if blocked {
                clearAdjustments()
                restoreSelectedDraft()
            }
        }
        .onDisappear { clearAdjustments() }
    }

    private func moveSelection(by delta: Int) {
        guard let current = selectedIndex, session.recipe.retouches.indices.contains(current + delta) else { return }
        selection = session.recipe.retouches[current + delta].id
    }

    private func clearAdjustments() {
        radiusAdjustment = nil
        softnessAdjustment = nil
    }

    private func restoreSelectedDraft() {
        if let selection, let current = session.recipe.retouches.first(where: { $0.id == selection }) {
            selectedRadius = current.radius
            selectedSoftness = current.softness
        }
    }

    private func finishAdjustment(_ editing: Bool, field: Field) {
        if editing {
            let token: Adjustment?
            if !mutationBlocked, let selection,
               let original = session.recipe.retouches.first(where: { $0.id == selection }) {
                token = Adjustment(id: selection, original: original)
            } else { token = nil }
            if field == .radius { radiusAdjustment = token }
            else { softnessAdjustment = token }
            return
        }
        let token = field == .radius ? radiusAdjustment : softnessAdjustment
        if field == .radius { radiusAdjustment = nil }
        else { softnessAdjustment = nil }
        // A second finger can select/undo another spot while a slider is
        // down. Never reinterpret that slider's eventual release as the
        // current selection. Each field has an independent token.
        guard let token, !mutationBlocked, selection == token.id,
              session.recipe.retouches.first(where: { $0.id == token.id }) == token.original else {
            restoreSelectedDraft()
            return
        }
        session.adjustRetouch(id: token.id,
                              radius: field == .radius ? selectedRadius : token.original.radius,
                              softness: field == .softness ? selectedSoftness : token.original.softness)
    }
}
