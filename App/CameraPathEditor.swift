import SwiftUI
import EditingCore

/// Changes remain local until Apply. The diagram is a camera framing guide,
/// not a decoded preview; playback uses the shared native graph on commit.
struct CameraPathEditor: View {
    @Environment(\.editorPalette) private var palette
    @State private var draft: CameraCurve
    @State private var selected = 0
    @State private var insertion = 500.0
    let replacesPreset: Bool
    let sourceTicks: Int64
    let apply: (CameraCurve) -> Void
    let cancel: () -> Void

    init(initial: CameraCurve, replacesPreset: Bool, sourceTicks: Int64,
         apply: @escaping (CameraCurve) -> Void, cancel: @escaping () -> Void) {
        _draft = State(initialValue: initial)
        self.replacesPreset = replacesPreset
        self.sourceTicks = sourceTicks
        self.apply = apply
        self.cancel = cancel
    }

    private var index: Int { min(selected, draft.points.count-1) }
    private var key: CameraCurve.Keyframe { draft.points[index] }
    private var movable: Bool { index > 0 && index < draft.points.count-1 }
    private var limit: Int { CameraCurve.panLimit(zoom: key.zoom) }

    private var validClock: Bool {
        guard sourceTicks > 0 else { return false }
        let ticks = draft.points.map { p in
            (sourceTicks / 1000) * Int64(p.position) + (sourceTicks % 1000) * Int64(p.position) / 1000
        }
        return zip(ticks, ticks.dropFirst()).allSatisfy { $0.0 < $0.1 }
    }

    private func edit(position: Int? = nil, zoom: Int? = nil, x: Int? = nil, y: Int? = nil) {
        var p = key.position
        if let position, movable {
            p = min(draft.points[index+1].position-1, max(draft.points[index-1].position+1, position))
        }
        if let next = draft.replacing(at: index, position: p, zoom: zoom ?? key.zoom, x: x ?? key.x, y: y ?? key.y) {
            draft = next
        }
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button("Cancel", action: cancel)
                Spacer()
                Text("Camera path").font(.headline)
                Spacer()
                Button("Apply") { apply(draft) }.fontWeight(.semibold).disabled(!validClock)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if replacesPreset {
                        Text("Apply replaces the motion preset.").font(.caption).foregroundStyle(.secondary)
                    }
                    framing.frame(height: 100).accessibilityHidden(true)
                    HStack {
                        Text("Framing guide").font(.caption)
                        Spacer()
                        Text("\(draft.points.count)/\(CameraCurve.maximumCount)").font(.caption.monospacedDigit())
                    }
                    keyStrip
                    HStack {
                        Text("Key \(index+1) · \(Double(key.position)/10, specifier: "%.1f")%")
                            .font(.caption.monospacedDigit())
                        Spacer()
                        Button(role: .destructive) {
                            if let next = draft.removing(at: index) { selected = max(0,index-1); draft = next }
                        } label: { Image(systemName: "trash").frame(minWidth: 32, minHeight: 32) }
                            .disabled(!movable).accessibilityLabel("Delete camera keyframe")
                    }
                    control("Time", value: Double(key.position), range: 0...1000, disabled: !movable) { edit(position: Int($0)) }
                    control("Zoom", value: Double(key.zoom), range: 100...250) { edit(zoom: Int($0)) }
                    control("Pan X", value: Double(key.x), range: -Double(max(1,limit))...Double(max(1,limit)), disabled: limit == 0) { edit(x: Int($0)) }
                    control("Pan Y", value: Double(key.y), range: -Double(max(1,limit))...Double(max(1,limit)), disabled: limit == 0) { edit(y: Int($0)) }
                    HStack {
                        Slider(value: $insertion, in: 1...999, step: 1).accessibilityLabel("New camera keyframe source position")
                        Text("\(insertion/10, specifier: "%.1f")%").font(.caption.monospacedDigit())
                        Button {
                            if let next = draft.inserting(position: Int(insertion)) {
                                draft = next
                                selected = next.points.firstIndex { $0.position == Int(insertion) } ?? index
                            }
                        } label: { Label("Add", systemImage: "plus.circle") }
                            .disabled(draft.points.count >= CameraCurve.maximumCount || draft.points.contains { $0.position == Int(insertion) })
                    }
                    Text(validClock ? "Zoom and pan follow source time. Apply once, then play to review." : "These keys are too close for this source duration.")
                        .font(.caption).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }
        }.padding(12).frame(idealWidth: 320, maxWidth: 340, maxHeight: 460)
    }

    private var keyStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(draft.points.enumerated()), id: \.offset) { i, point in
                    Button { selected = i } label: {
                        Text("\(Double(point.position)/10, specifier: "%.1f")%")
                            .font(.caption.monospacedDigit()).padding(8)
                            .background(i == index ? palette.mint.opacity(0.25) : palette.raised, in: Capsule())
                    }.buttonStyle(.plain)
                        .accessibilityLabel("Camera keyframe \(i+1)")
                        .accessibilityAddTraits(i == index ? .isSelected : [])
                }
            }
        }
    }

    private func control(_ title: String, value: Double, range: ClosedRange<Double>, disabled: Bool = false,
                         change: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(title).font(.caption).frame(width: 48, alignment: .leading)
            AdjustmentRuler(value: Binding(get: { value }, set: change), range: range, step: 1, label: title)
                .disabled(disabled).accessibilityLabel(title)
            Text(title == "Time" || title.hasPrefix("Pan") ? "\(value/10, specifier: "%.1f")%" : "\(Int(value))%")
                .font(.caption.monospacedDigit()).frame(width: 58, alignment: .trailing)
        }
    }

    private var framing: some View {
        GeometryReader { proxy in
            let w = min(proxy.size.width/2.5, proxy.size.height*1.6/2.5)
            let h = w/1.6
            ZStack {
                RoundedRectangle(cornerRadius: 9).fill(palette.raised)
                Rectangle().fill(palette.mint.opacity(0.16))
                    .overlay { Rectangle().stroke(palette.mint.opacity(0.8), lineWidth: 1) }
                    .frame(width: w*CGFloat(key.zoom)/100, height: h*CGFloat(key.zoom)/100)
                    .offset(x: w*CGFloat(key.x)/1000, y: h*CGFloat(key.y)/1000)
                Rectangle().stroke(.primary, style: StrokeStyle(lineWidth: 1.5, dash: [4,3]))
                    .frame(width: w, height: h)
                Image(systemName: "plus").font(.caption).foregroundStyle(.primary)
            }.clipped()
        }
    }
}
