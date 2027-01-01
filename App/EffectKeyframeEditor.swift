import SwiftUI
import EditingCore

/// Compact local curve editor: gesture updates affect only the panel draft.
/// Numeric sliders support precision and VoiceOver without a drag.
struct EffectKeyframeEditor: View {
    @Environment(\.editorPalette) private var palette
    let curve: EffectKeyframeCurve
    let update: (EffectKeyframeCurve) -> Void
    @State private var selected = 0
    @State private var dragging: Int?
    @State private var insertion = 500.0

    private var index: Int { min(selected, curve.points.count - 1) }
    private var key: EffectKeyframeCurve.Keyframe { curve.points[index] }
    private var movable: Bool { index > 0 && index < curve.points.count - 1 }
    private func limits(_ i: Int) -> ClosedRange<Int> {
        if i == 0 { return 0...0 }
        if i == curve.points.count - 1 { return 1000...1000 }
        return (curve.points[i-1].position + 1)...(curve.points[i+1].position - 1)
    }
    private func edit(_ i: Int, position: Int, value: Int) {
        guard curve.points.indices.contains(i) else { return }
        let range = limits(i)
        let x = min(range.upperBound, max(range.lowerBound, position))
        if let next = curve.replacing(at: i, position: x, value: min(100, max(0, value))) {
            update(next)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Source keyframes").font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(curve.points.count)/\(EffectKeyframeCurve.maximumCount)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            graph.frame(height: 114)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Button { selected = max(0, index - 1) } label: { Image(systemName: "chevron.left").frame(minWidth: 32, minHeight: 32) }
                    .disabled(index == 0).accessibilityLabel("Previous keyframe")
                Text("Key \(index + 1) · \(Double(key.position) / 10, specifier: "%.1f")%")
                    .font(.caption.monospacedDigit())
                Button { selected = min(curve.points.count-1, index+1) } label: { Image(systemName: "chevron.right").frame(minWidth: 32, minHeight: 32) }
                    .disabled(index == curve.points.count-1).accessibilityLabel("Next keyframe")
                Spacer()
                Button(role: .destructive) {
                    if let next = curve.removing(at: index) { selected = max(0, index-1); update(next) }
                } label: { Image(systemName: "trash").frame(minWidth: 32, minHeight: 32) }
                    .disabled(!movable).accessibilityLabel("Delete keyframe")
            }.buttonStyle(.borderless)
            HStack {
                Text("Time").font(.caption).frame(width: 56, alignment: .leading)
                Slider(value: Binding(get: { Double(key.position) }, set: {
                    edit(index, position: Int($0.rounded()), value: key.value)
                }), in: 0...1000, step: 1)
                    .disabled(!movable).accessibilityLabel("Keyframe source position")
            }
            HStack {
                Text("Level").font(.caption).frame(width: 56, alignment: .leading)
                AdjustmentRuler(value: Binding(get: { Double(key.value) }, set: {
                    edit(index, position: key.position, value: Int($0.rounded()))
                }), range: 0...100, step: 1, label: "Keyframe level").accessibilityLabel("Keyframe level")
                Text("\(key.value)%").font(.caption.monospacedDigit())
            }
            HStack {
                Slider(value: $insertion, in: 1...999, step: 1).accessibilityLabel("New keyframe source position")
                Text("\(insertion / 10, specifier: "%.1f")%").font(.caption.monospacedDigit())
                Button {
                    if let next = curve.inserting(position: Int(insertion)) {
                        selected = next.points.firstIndex { $0.position == Int(insertion) } ?? index
                        update(next)
                    }
                } label: { Label("Add", systemImage: "plus.circle.fill").font(.caption.weight(.semibold)) }
                    .disabled(curve.points.count >= EffectKeyframeCurve.maximumCount ||
                              curve.points.contains { $0.position == Int(insertion) })
            }
            Text("Drag a point or use the sliders. Endpoints stay at 0% and 100%; the curve follows the source through edits.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var graph: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 14
            let w = max(1, proxy.size.width - 2*inset)
            let h = max(1, proxy.size.height - 2*inset)
            let point: (Double, Double) -> CGPoint = { position, value in
                CGPoint(x: inset + CGFloat(position) * w, y: inset + CGFloat(1-value) * h)
            }
            ZStack {
                Path { p in
                    p.move(to: point(0, 0)); p.addLine(to: point(1, 0))
                    p.move(to: point(0, 0.5)); p.addLine(to: point(1, 0.5))
                    p.move(to: point(0, 1)); p.addLine(to: point(1, 1))
                }.stroke(palette.mint.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
                Path { p in
                    // Sample every interval separately so narrow peaks are not missed.
                    for i in 0..<(curve.points.count-1) {
                        let a = Double(curve.points[i].position)/1000
                        let b = Double(curve.points[i+1].position)/1000
                        for j in 0...12 {
                            let t = a + (b-a)*Double(j)/12
                            let v = curve.multiplier(progress: t)
                            if i == 0 && j == 0 { p.move(to: point(t, v)) } else { p.addLine(to: point(t, v)) }
                        }
                    }
                }.stroke(palette.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: point(insertion/1000, 0)); p.addLine(to: point(insertion/1000, 1))
                }.stroke(palette.lavender.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                ForEach(curve.points.indices, id: \.self) { i in
                    let k = curve.points[i]
                    Circle().fill(i == index ? palette.mint : palette.lavender)
                        .frame(width: i == index ? 15 : 10, height: i == index ? 15 : 10)
                        .position(point(Double(k.position)/1000, Double(k.value)/100))
                }
            }.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                    if dragging == nil {
                        // Select the nearest existing handle only. Empty space
                        // sets the insertion marker without changing the curve.
                        let nearest = curve.points.indices.min { a,b in
                            func distance(_ i: Int) -> CGFloat {
                                let k = curve.points[i], p = point(Double(k.position)/1000, Double(k.value)/100)
                                return hypot(p.x-gesture.startLocation.x, p.y-gesture.startLocation.y)
                            }
                            return distance(a) < distance(b)
                        }
                        if let i = nearest {
                            let k = curve.points[i], p = point(Double(k.position)/1000, Double(k.value)/100)
                            if hypot(p.x-gesture.startLocation.x, p.y-gesture.startLocation.y) <= 23 {
                                dragging = i; selected = i
                            } else { dragging = -1 }
                        }
                    }
                    let x = min(1000, max(0, Int(((gesture.location.x-inset)/w*1000).rounded())))
                    let y = min(100, max(0, Int(((1-(gesture.location.y-inset)/h)*100).rounded())))
                    if let i = dragging, i >= 0, curve.points.indices.contains(i) {
                        if abs(gesture.translation.width) + abs(gesture.translation.height) >= 3 {
                            edit(i, position: x, value: y)
                        }
                    } else { insertion = Double(min(999, max(1,x))) }
                }.onEnded { _ in dragging = nil })
                .accessibilityHidden(true)
        }
    }
}
