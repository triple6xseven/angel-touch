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
    @Environment(\.editorPalette) private var palette
    let clip: Clip
    let photoCount: Int
    let apply: (MotionPreset?) -> Void
    let animate: (SlideshowMotion) -> Void
    @State private var pattern: SlideshowMotion?

    private var current: MotionPreset? { clip.motion?.preset }

    var body: some View {
        Menu {
            if clip.visualLayout?.webcam != nil {
                Text("Reset MultiView to add motion.")
            } else {
                Button("None", systemImage: current == nil ? "checkmark" : "circle.slash") { apply(nil) }
                Section("Motion over this clip") {
                    ForEach(MotionPreset.allCases, id: \.self) { preset in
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
