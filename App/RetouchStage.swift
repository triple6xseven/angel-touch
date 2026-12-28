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
    func sourcePoint(_ location: CGPoint, edit: PhotoEdit, source: CGSize, pixels: CGSize) -> CGPoint? {
        guard !area.isEmpty, viewBounds.contains(location), location.x >= area.minX, location.x <= area.maxX,
              location.y >= area.minY, location.y <= area.maxY,
              let point = edit.sourcePoint(x: (location.x - area.minX) / area.width,
                                           y: (location.y - area.minY) / area.height,
                                           width: Int(source.width), height: Int(source.height)) else { return nil }
        return RetouchSpot.snap(CGPoint(x: point.x, y: point.y), to: pixels)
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
    @ObservedObject var session: StudioSession
    @Binding var mode: RetouchMode
    @Binding var donor: CGPoint?
    @Binding var zoom: Double
    @Binding var pan: CGSize
    let radius: Double
    let softness: Double
    let matchLighting: Bool
    let comparing: Bool
    @GestureState private var displacement: CGSize = .zero
    @GestureState private var tip: CGPoint? = nil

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
                    Color.black.opacity(0.30)
                    ZStack {
                        TransparencyGrid()
                        Image(decorative: image, scale: 1).resizable().interpolation(.high)
                    }
                    .frame(width: viewport.area.width, height: viewport.area.height)
                    .position(x: viewport.area.midX, y: viewport.area.midY)
                    if !comparing {
                        if mode != .automatic, let donor, let point = viewport.displayPoint(donor, edit: session.edit, source: dimensions) {
                            Circle().strokeBorder(.cyan, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                                .frame(width: max(8, radiusInView * 2), height: max(8, radiusInView * 2))
                                .overlay { Image(systemName: "plus").font(.caption.bold()).foregroundStyle(.cyan) }
                                .position(point)
                        }
                        if let tip, mode != .pan {
                            Circle().strokeBorder(.white, lineWidth: 1.5)
                                .frame(width: max(6, radiusInView * 2), height: max(6, radiusInView * 2))
                                .position(tip)
                        }
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating($displacement) { value, state, _ in
                        if mode == .pan { state = value.translation }
                    }
                    .updating($tip) { value, state, _ in
                        if mode != .pan && !comparing && !session.rendering { state = value.location }
                    }
                    .onEnded { value in
                        if mode == .pan {
                            pan = RetouchViewport(view: proxy.size,
                                image: CGSize(width: image.width, height: image.height), zoom: zoom,
                                requestedPan: CGSize(width: pan.width + value.translation.width,
                                                     height: pan.height + value.translation.height)).pan
                            return
                        }
                        guard !comparing, session.busy == nil, !session.rendering, !session.previewFailed,
                              hypot(value.translation.width, value.translation.height) < 9,
                              let point = viewport.sourcePoint(value.location, edit: session.edit,
                                                               source: dimensions, pixels: session.uprightPixels)
                        else { return }
                        if mode == .automatic {
                            session.autoRetouch(target: point, radius: radius, softness: softness, matchLighting: matchLighting)
                        } else if mode == .sample || donor == nil {
                            donor = point
                            mode = .spot
                        } else if let donor,
                                  let spot = RetouchSpot(donor: donor, target: point, radius: radius, softness: softness) {
                            session.retouch(spot)
                        }
                    })
                .onChange(of: zoom) { _, value in
                    pan = RetouchViewport(view: proxy.size, image: CGSize(width: image.width, height: image.height),
                                          zoom: value, requestedPan: pan).pan
                }
                .onChange(of: proxy.size) { _, value in
                    pan = RetouchViewport(view: value, image: CGSize(width: image.width, height: image.height),
                                          zoom: zoom, requestedPan: pan).pan
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(comparing ? "Before retouch" : "Retouch photo")
                .accessibilityHint("Tap a blemish in Auto mode, or choose Sample to select clean texture. Pan moves the enlarged view.")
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
    let comparing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Retouch mode", selection: $mode) {
                ForEach(RetouchMode.allCases, id: \.self) { item in
                    Text(LocalizedStringKey(item.rawValue)).tag(item)
                }
            }.pickerStyle(.segmented)
            Text(LocalizedStringKey(mode == .pan ? "Drag the enlarged view without changing the crop."
                 : mode == .automatic ? "Tap a blemish. Nearby matching texture is selected locally; use Sample for tricky edges."
                 : donor == nil || mode == .sample ? "Tap nearby clean texture to sample it."
                 : "Tap each blemish to replace it with sampled texture. Choose Sample again to change texture."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Samples always use the original photo, not replacement backgrounds or prior retouch spots.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("Radius")
                Slider(value: $radius, in: RetouchSpot.radiusRange)
                    .accessibilityLabel("Retouch radius")
                Text(radius, format: .percent.precision(.fractionLength(1)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack {
                Text("Softness")
                Slider(value: $softness, in: RetouchSpot.softnessRange)
                    .accessibilityLabel("Retouch softness")
                Text("\(Int((softness * 100).rounded()))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if mode == .automatic {
                Toggle("Match lighting", isOn: $matchLighting)
                    .font(.subheadline)
                    .accessibilityHint("Gently matches the sampled patch exposure when neighboring light is consistent.")
            }
            HStack {
                Text("View")
                Slider(value: $zoom, in: 1...5).accessibilityLabel("Preview magnification")
                Button("Fit") { zoom = 1 }.buttonStyle(.bordered)
            }
            HStack {
                Text("\(session.recipe.retouches.count) / \(RetouchSpot.limit) spots")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear spots", systemImage: "xmark.circle") {
                    session.change { $0.retouches = [] }
                    donor = nil
                    mode = .automatic
                }.disabled(session.recipe.retouches.isEmpty || comparing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
