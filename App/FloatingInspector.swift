import SwiftUI
import EditingCore

/// One movable inspector inside the editor's existing safe-area workspace.
/// The underlying editor remains interactive everywhere outside this panel.
struct FloatingInspector<Content: View>: View {
    @Environment(\.editorPalette) private var palette
    let base: FloatingInspectorLayout
    let commit: (FloatingInspectorLayout) -> Void
    let dock: () -> Void
    let content: Content
    @GestureState private var move: CGSize?
    @GestureState private var resize: CGSize?
    @State private var moveBase: FloatingInspectorLayout?
    @State private var resizeBase: FloatingInspectorLayout?

    init(base: FloatingInspectorLayout, commit: @escaping (FloatingInspectorLayout) -> Void,
         dock: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.base = base; self.commit = commit; self.dock = dock; self.content = content()
    }

    var body: some View {
        let moving = moveBase == base ? base.moved(dx: Double((move ?? .zero).width), dy: Double((move ?? .zero).height)) : base
        let live = resizeBase == base ? moving.resized(dx: Double((resize ?? .zero).width), dy: Double((resize ?? .zero).height)) : moving
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                moveHandle
                Menu {
                    Button("Top left") { commit(base.moved(dx: -base.containerWidth, dy: -base.containerHeight, snap: true)) }
                    Button("Top right") { commit(base.moved(dx: base.containerWidth, dy: -base.containerHeight, snap: true)) }
                    Button("Bottom left") { commit(base.moved(dx: -base.containerWidth, dy: base.containerHeight, snap: true)) }
                    Button("Bottom right") { commit(base.moved(dx: base.containerWidth, dy: base.containerHeight, snap: true)) }
                    Button("Larger") { commit(base.resized(dx: 30, dy: 24)) }
                    Button("Smaller") { commit(base.resized(dx: -30, dy: -24)) }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }.accessibilityLabel("Floating panel position and size")
                Button(action: dock) {
                    Image(systemName: "rectangle.split.2x1").frame(width: 44, height: 44)
                }.accessibilityLabel("Dock tools")
            }.font(.subheadline.weight(.semibold))
            Rectangle().fill(palette.hairline).frame(height: 1)
            ScrollView {
                content.padding(6)
            }.scrollIndicators(.visible)
            HStack {
                Spacer()
                resizeHandle
            }
            .frame(height: 44)
        }
        .buttonStyle(.plain)
        .frame(width: CGFloat(live.width), height: CGFloat(live.height))
        .background(palette.ground, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(palette.hairline, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 3)
        .position(x: CGFloat(live.x + live.width / 2), y: CGFloat(live.y + live.height / 2))
        .onDisappear { moveBase = nil; resizeBase = nil }
        // GestureState also resets on cancellation, when onEnded is not called.
        .onChange(of: move == nil) { _, ended in if ended { moveBase = nil } }
        .onChange(of: resize == nil) { _, ended in if ended { resizeBase = nil } }
    }

    private var moveHandle: some View {
        Label("Tools", systemImage: "line.3.horizontal")
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.leading, 10)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($move) { value, state, _ in state = value.translation }
                .onChanged { _ in if moveBase == nil { moveBase = base } }
                .onEnded { value in
                    defer { moveBase = nil }
                    guard moveBase == base, abs(value.translation.width) + abs(value.translation.height) >= 1 else { return }
                    commit(base.moved(dx: Double(value.translation.width), dy: Double(value.translation.height), snap: true))
                })
            .accessibilityLabel("Move floating tools. Position also available in the menu.")
    }

    private var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(palette.mint)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($resize) { value, state, _ in state = value.translation }
                .onChanged { _ in if resizeBase == nil { resizeBase = base } }
                .onEnded { value in
                    defer { resizeBase = nil }
                    guard resizeBase == base, abs(value.translation.width) + abs(value.translation.height) >= 1 else { return }
                    commit(base.resized(dx: Double(value.translation.width), dy: Double(value.translation.height)))
                })
            .accessibilityLabel("Resize floating tools. Size also available in the menu.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: commit(base.resized(dx: 30, dy: 24))
                case .decrement: commit(base.resized(dx: -30, dy: -24))
                @unknown default: break
                }
            }
    }
}
