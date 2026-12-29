import SwiftUI
import EditingCore

private extension MotionPreset {
    var title: String {
        switch self {
        case .pushIn: "Push in"
        case .pullOut: "Pull out"
        case .driftLeft: "Drift left"
        case .driftRight: "Drift right"
        case .driftUp: "Drift up"
        case .driftDown: "Drift down"
        case .punch: "motion.punch"
        case .custom: "Camera path"
        }
    }

    var icon: String {
        switch self {
        case .pushIn: "plus.magnifyingglass"
        case .pullOut: "minus.magnifyingglass"
        case .driftLeft: "arrow.left"
        case .driftRight: "arrow.right"
        case .driftUp: "arrow.up"
        case .driftDown: "arrow.down"
        case .punch: "bolt"
        case .custom: "point.topleft.down.to.point.bottomright.curvepath"
        }
    }
}

struct MotionMenu: View {
    @Environment(\.editorPalette) private var palette
    let clip: Clip
    let photoCount: Int
    let apply: (MotionPreset?) -> Void
    let applyCurve: (CameraCurve) -> Void
    let animate: (SlideshowMotion) -> Void
    @State private var pattern: SlideshowMotion?
    @State private var editingPath = false

    private var current: MotionPreset? { clip.motion?.preset }
    private var sourceTicks: Int64 {
        guard let motion = clip.motion, motion.preset == .custom else { return clip.sourceDurationTicks }
        return motion.sourceEndTicks - motion.sourceStartTicks
    }

    var body: some View {
        Menu {
            if clip.visualLayout?.webcam != nil {
                Text("Reset MultiView to add motion.")
            } else {
                Button("None", systemImage: current == nil ? "checkmark" : "circle.slash") { apply(nil) }
                Section("Motion over this clip") {
                    Button(current == .custom ? "Edit camera path" : "New camera path", systemImage: MotionPreset.custom.icon) {
                        editingPath = true
                    }
                    ForEach(MotionPreset.allCases.filter { $0 != .custom }, id: \.self) { preset in
                        Button(LocalizedStringKey(preset.title), systemImage: preset == current ? "checkmark" : preset.icon) {
                            apply(preset)
                        }
                    }
                }
            }
            if photoCount > 0 {
                Section {
                    Button("Alternate push and pull", systemImage: "plus.magnifyingglass") { pattern = .zoom }
                    Button("Alternate left and right", systemImage: "arrow.left.and.right") { pattern = .drift }
                } header: {
                    Text("Photos without motion") + Text(" · \(photoCount)")
                }
            }
        } label: {
            ShelfTile(title: current?.title ?? "Motion", icon: current?.icon ?? "arrow.up.left.and.down.right",
                      accent: current == nil ? palette.lavender : palette.mint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Motion")
        .accessibilityValue(Text(LocalizedStringKey(current?.title ?? "None")))
        .accessibilityHint("Choose a camera move for this shot.")
        .popover(isPresented: $editingPath) {
            CameraPathEditor(initial: clip.motion?.curve ?? .neutral,
                             replacesPreset: current != nil && current != .custom,
                             sourceTicks: sourceTicks,
                             apply: { curve in editingPath = false; applyCurve(curve) },
                             cancel: { editingPath = false })
                .presentationCompactAdaptation(.popover)
        }
        .confirmationDialog("Animate photos on this track?",
                            isPresented: Binding(get: { pattern != nil }, set: { if !$0 { pattern = nil } }),
                            titleVisibility: .visible, presenting: pattern) { choice in
            Button("Apply to photos") { animate(choice) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Existing motion and MultiView clips stay unchanged. Undo reverses the batch.")
        }
    }
}

struct CloseGapsTile: View {
    @Environment(\.editorPalette) private var palette
    let close: () -> Void
    @State private var confirming = false

    var body: some View {
        Button { confirming = true } label: {
            ShelfTile(title: "Close gaps", icon: "arrow.right.and.line.vertical.and.arrow.left",
                      accent: palette.mint)
        }.buttonStyle(.plain)
        .confirmationDialog("Close gaps on this track?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Close gaps", action: close)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Later clips move left. Other tracks stay in place, which can change sync. You can undo this edit.")
        }
    }
}
