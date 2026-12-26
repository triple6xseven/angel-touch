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
        case .punch: "Punch"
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
        }
    }
}

struct MotionMenu: View {
    let clip: Clip
    let apply: (MotionPreset?) -> Void

    private var current: MotionPreset? { clip.motion?.preset }

    var body: some View {
        Menu {
            if clip.visualLayout?.webcam != nil {
                Text("Reset MultiView to add motion.")
            } else {
                Button("None", systemImage: current == nil ? "checkmark" : "circle.slash") { apply(nil) }
                Section("Motion over this clip") {
                    ForEach(MotionPreset.allCases, id: \.self) { preset in
                        Button(preset.title, systemImage: preset == current ? "checkmark" : preset.icon) {
                            apply(preset)
                        }
                    }
                }
            }
        } label: {
            ShelfTile(title: current?.title ?? "Motion", icon: current?.icon ?? "arrow.up.left.and.down.right",
                      accent: current == nil ? EditorPalette.lavender : EditorPalette.mint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Motion")
        .accessibilityValue(current?.title ?? "None")
        .accessibilityHint("Choose a camera move for this shot.")
    }
}
