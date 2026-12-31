import SwiftUI
import EditingCore

/// Only this narrow overlay processes live drag samples. The editing model,
/// player item, source decode and lane index are untouched until release.
@MainActor
struct DirectTrimHandle: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    let plan: DirectTrimPlan
    let pointsPerTick: Double
    let magnet: Bool
    let disabled: Bool
    let rail: Bool
    let active: (Bool) -> Void
    let commit: (DirectTrimPlan, Int64) -> Void
    @GestureState private var gestureActive = false
    @State private var draft: PrecisionTrimDrag?
    @State private var tick: Int64?
    @State private var captured: DirectTrimPlan?
    @State private var capturedScale: Double?
    @State private var wasCancelled = false

    private var title: LocalizedStringKey { plan.edge == .leading ? "Trim start" : "Trim end" }
    private var shown: Int64 { tick ?? plan.origin }

    var body: some View {
        ZStack(alignment: plan.edge == .leading ? .leading : .trailing) {
            if rail {
                RoundedRectangle(cornerRadius: 8).fill(palette.mint.opacity(0.19))
            } else {
                RoundedRectangle(cornerRadius: 5)
                    .fill(palette.mint).frame(width: 11)
            }
            Image(systemName: rail ? (plan.edge == .leading ? "rectangle.leadinghalf.inset.filled" : "rectangle.trailinghalf.inset.filled") : "line.3.horizontal")
                .rotationEffect(.degrees(rail ? 0 : 90))
                .font(.system(size: rail ? 17 : 9, weight: .bold))
                .foregroundStyle(rail ? palette.mint : palette.ground)
                .frame(width: rail ? 44 : 11)
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .overlay(alignment: plan.edge == .leading ? .leading : .trailing) {
            if let tick, !rail {
                Rectangle().fill(palette.mint)
                    .frame(width: 2)
                    .offset(x: CGFloat(Double(tick - plan.origin) * pointsPerTick))
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let draft, let tick {
                let ruler=TrimRulerWindow(center:tick,bounds:plan.bounds,pointsPerTick:pointsPerTick,fine:draft.fine,gridStep:plan.gridStep)
                VStack(spacing: 2) {
                    Text(String(format: "%.3f s", Double(tick) / Double(Project.timescale)))
                        .font(.caption2.monospacedDigit().weight(.bold))
                    HStack(spacing: 3) {
                        Image(systemName: draft.heldMagnet == nil ? "scope" : "magnet.fill")
                        Text(draft.fine ? "Fine" : "Trim").font(.caption2)
                    }
                    // A fixed-width, local magnified tick strip gives visual
                    // feedback without resizing the timeline under the finger.
                    HStack(alignment: .top, spacing: 5) {
                        ForEach(0..<9) { i in
                            Capsule().fill(i == 4 ? palette.mint : Color.secondary)
                                .opacity(ruler.marks[i] == nil ? 0.18 : 1)
                                .frame(width: i == 4 ? 2 : 1, height: i % 4 == 0 ? 10 : 5)
                        }
                    }
                    Text(String(format:"±%.1f ms",ruler.halfSpanMilliseconds))
                        .font(.system(size:9,weight:.medium,design:.monospaced))
                        .foregroundStyle(.secondary)
                }.padding(7).fixedSize().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .offset(y: -24).allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .highPriorityGesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($gestureActive) { _, flag, _ in flag = true }
            .onChanged { value in
                guard !disabled, !wasCancelled else { return }
                let time = value.time.timeIntervalSinceReferenceDate
                if draft == nil {
                    captured = plan; capturedScale = pointsPerTick
                    draft = PrecisionTrimDrag(origin: plan.origin, x: Double(value.startLocation.x), time: time - 0.016)
                    active(true)
                }
                guard let capture = captured, let scale = capturedScale,
                      capture == plan, scale == pointsPerTick, var current = draft else { cancel(); return }
                tick = current.update(x: Double(value.location.x), time: time,
                                      pointsPerTick: scale, plan: capture, magnet: magnet)
                draft = current
            }
            .onEnded { value in
                var candidate = tick
                let snapshot = captured
                let admitted = !disabled && !wasCancelled && snapshot == plan && capturedScale == pointsPerTick
                if admitted, var current=draft, let snapshot,let scale=capturedScale {
                    candidate=current.update(x:Double(value.location.x),time:value.time.timeIntervalSinceReferenceDate,
                        pointsPerTick:scale,plan:snapshot,magnet:magnet)
                }
                clear()
                if admitted, let candidate, let snapshot, candidate != snapshot.origin { commit(snapshot, candidate) }
            })
        .onChange(of: gestureActive) { _, value in
            if !value { clear() }
        }
        .onChange(of: plan) { _, _ in if draft != nil { cancel() } }
        .onChange(of: pointsPerTick) { _, _ in if draft != nil { cancel() } }
        .onChange(of: disabled) { _, value in if value { cancel() } }
        .onChange(of: scenePhase) { _, value in if value != .active { cancel() } }
        .onDisappear { clear() }
        .opacity(disabled ? 0.4 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(Text(String(format: "%.3f s", Double(shown) / Double(Project.timescale))))
        .accessibilityHint("Drag the edge; swipe up or down for one legal edit boundary")
        .accessibilityIdentifier("timeline.trim." + plan.edge.rawValue)
        .accessibilityAdjustableAction { direction in
            guard !disabled, draft == nil else { return }
            let target: Int64
            switch direction {
            case .increment: target = plan.origin + min(plan.gridStep, plan.bounds.upperBound - plan.origin)
            case .decrement: target = plan.origin - min(plan.gridStep, plan.origin - plan.bounds.lowerBound)
            @unknown default: return
            }
            if target != plan.origin { commit(plan, target) }
        }
    }

    private func cancel() { if draft != nil { wasCancelled = true; active(false); draft = nil; tick = nil; captured = nil; capturedScale = nil } }
    private func clear() {
        let hadDraft = draft != nil
        draft = nil; tick = nil; captured = nil; capturedScale = nil; wasCancelled = false
        if hadDraft { active(false) }
    }
}
