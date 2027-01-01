import SwiftUI
import EditingCore

/// Brief press then drag reserves ordinary swipes for timeline scrolling.
/// The translucent preview moves on the existing lane grid; it never
/// changes the actual clip or player until a legal drop is released.
@MainActor
struct DirectMoveInteraction: ViewModifier {
    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    let project: Project
    let clipID: UUID
    let pointsPerTick: Double
    let laneStride: CGFloat
    let magnet: Bool
    let disabled: Bool
    let active: (Bool) -> Void
    let commit: (DirectMovePlan, DirectMovePlan.Placement) -> Void
    @GestureState private var gestureActive = false
    @State private var snapshot: DirectMovePlan?
    @State private var capturedProject: Project?
    @State private var placement: DirectMovePlan.Placement?
    @State private var translation: CGSize = .zero
    @State private var capturedScale: Double?
    @State private var capturedLaneStride: CGFloat?
    @State private var cancelled = false

    func body(content: Content) -> some View {
        content
            .opacity(snapshot == nil ? 1 : 0.35)
            .overlay {
                if let snapshot {
                    let sourceLane = snapshot.tracks.firstIndex(of: snapshot.clip.track) ?? 0
                    let targetLane = placement.flatMap { snapshot.tracks.firstIndex(of: $0.track) }
                    let offset = placement.map { CGFloat(Double($0.start - snapshot.clip.timelineStartTicks) * pointsPerTick) }
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill((placement == nil ? Color.red : palette.mint).opacity(0.33))
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(placement == nil ? .red : palette.mint, lineWidth: 2)
                        Image(systemName: placement == nil ? "xmark.circle" : placement?.magnet == true ? "magnet.fill" : "arrow.up.and.down.and.arrow.left.and.right")
                            .font(.caption.weight(.bold)).foregroundStyle(.white)
                    }.offset(x: offset ?? translation.width,
                             y: targetLane.map { CGFloat($0-sourceLane) * laneStride } ?? translation.height)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .highPriorityGesture(LongPressGesture(minimumDuration: 0.28, maximumDistance: 12)
                .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
                .updating($gestureActive) { value, flag, _ in
                    switch value { case .second(true, _): flag = true; default: break }
                }
                .onChanged { value in
                    guard !disabled, !cancelled, case let .second(true, drag) = value else { return }
                    if snapshot == nil {
                        guard let plan = DirectMovePlan(project: project, clipID: clipID) else { return }
                        snapshot = plan; capturedProject = project; capturedScale = pointsPerTick
                        capturedLaneStride = laneStride; active(true)
                    }
                    guard let snapshot, capturedProject == project, capturedScale == pointsPerTick,
                          capturedLaneStride == laneStride else { abort(); return }
                    guard let drag else { return }
                    translation = drag.translation
                    placement = resolve(snapshot, translation: drag.translation)
                }
                .onEnded { value in
                    let old = snapshot
                    let allowed = !disabled && !cancelled && capturedProject == project &&
                        capturedScale == pointsPerTick && capturedLaneStride == laneStride
                    // The last changed sample can be on a different lane or
                    // on the legal side of a collision. Resolve the real
                    // release location instead of committing the old preview.
                    var result: DirectMovePlan.Placement?
                    if allowed, let old, case let .second(true, drag) = value, let drag {
                        result = resolve(old, translation: drag.translation)
                    }
                    clear()
                    if let old, let result,
                       result.track != old.clip.track || result.start != old.clip.timelineStartTicks {
                        commit(old, result)
                    }
                })
            .onChange(of: gestureActive) { _, flag in if !flag { clear() } }
            .onChange(of: project) { _, _ in if snapshot != nil { abort() } }
            .onChange(of: pointsPerTick) { _, _ in if snapshot != nil { abort() } }
            .onChange(of: laneStride) { _, _ in if snapshot != nil { abort() } }
            .onChange(of: disabled) { _, value in if value { abort() } }
            .onChange(of: scenePhase) { _, value in if value != .active { abort() } }
            .onDisappear { clear() }
    }

    private func resolve(_ plan: DirectMovePlan, translation: CGSize) -> DirectMovePlan.Placement? {
        plan.placement(horizontalPoints: Double(translation.width), verticalPoints: Double(translation.height),
                       pointsPerTick: pointsPerTick, laneStride: Double(laneStride),
                       magnet: magnet, held: placement)
    }

    private func abort() {
        if snapshot != nil { cancelled = true; snapshot = nil; capturedProject = nil; placement = nil; capturedScale = nil; capturedLaneStride = nil; translation = .zero; active(false) }
    }
    private func clear() {
        let hadSnapshot = snapshot != nil
        snapshot = nil; capturedProject = nil; placement = nil; capturedScale = nil; capturedLaneStride = nil; translation = .zero; cancelled = false
        if hadSnapshot { active(false) }
    }
}
