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
                        snapshot = plan; capturedProject = project; capturedScale = pointsPerTick; active(true)
                    }
                    guard let snapshot, capturedProject == project, capturedScale == pointsPerTick else { abort(); return }
                    guard let drag, pointsPerTick > 0 else { return }
                    translation = drag.translation
                    let sourceLane = snapshot.tracks.firstIndex(of: snapshot.clip.track) ?? 0
                    let destination = sourceLane + Int((translation.height / laneStride).rounded())
                    guard snapshot.tracks.indices.contains(destination) else { placement = nil; return }
                    let delta = Double(translation.width) / pointsPerTick
                    let raw = Double(snapshot.clip.timelineStartTicks) + delta
                    guard raw.isFinite else { placement = nil; return }
                    let start = Int64(exactly: max(0, raw.rounded())) ?? Int64.max
                    placement = snapshot.placement(start: start, track: snapshot.tracks[destination],
                                                   pointsPerTick: pointsPerTick, magnet: magnet, held: placement)
                }
                .onEnded { _ in
                    let old = snapshot, result = placement
                    let allowed = !disabled && !cancelled && capturedProject == project && capturedScale == pointsPerTick
                    clear()
                    if allowed, let old, let result { commit(old, result) }
                })
            .onChange(of: gestureActive) { _, flag in if !flag { clear() } }
            .onChange(of: project) { _, _ in if snapshot != nil { abort() } }
            .onChange(of: pointsPerTick) { _, _ in if snapshot != nil { abort() } }
            .onChange(of: disabled) { _, value in if value { abort() } }
            .onChange(of: scenePhase) { _, value in if value != .active { abort() } }
            .onDisappear { clear() }
    }

    private func abort() {
        if snapshot != nil { cancelled = true; snapshot = nil; capturedProject = nil; placement = nil; capturedScale = nil; translation = .zero; active(false) }
    }
    private func clear() {
        let hadSnapshot = snapshot != nil
        snapshot = nil; capturedProject = nil; placement = nil; capturedScale = nil; translation = .zero; cancelled = false
        if hadSnapshot { active(false) }
    }
}
