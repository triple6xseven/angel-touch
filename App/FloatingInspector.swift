import SwiftUI
import EditingCore

/// One movable inspector inside the editor's existing safe-area workspace.
/// The underlying editor remains interactive everywhere outside this panel.
struct FloatingInspector<Content: View>: View {
    @Environment(\.editorPalette) private var palette
    let base: FloatingInspectorLayout
    let commit: (FloatingInspectorLayout) -> Void
    let dock: () -> Void
    let close: () -> Void
    let divider: Double?
    let inspectorOnRight: Bool
    @Binding var mode: FloatingWindowMode
    @Binding var magnet: Bool
    let content: Content
    @GestureState private var move: CGSize?
    @GestureState private var resize: CGSize?
    @State private var moveBase: FloatingInspectorLayout?
    @State private var resizeBase: FloatingInspectorLayout?

    init(base: FloatingInspectorLayout, commit: @escaping (FloatingInspectorLayout) -> Void,
         dock: @escaping () -> Void, close: @escaping () -> Void,
         divider: Double?, inspectorOnRight: Bool,
         mode: Binding<FloatingWindowMode>, magnet: Binding<Bool>,
         @ViewBuilder content: () -> Content) {
        self.base = base; self.commit = commit; self.dock = dock; self.close = close
        self.divider = divider; self.inspectorOnRight = inspectorOnRight
        _mode = mode; _magnet = magnet; self.content = content()
    }

    var body: some View {
        let moveResolution = moveBase == base && resizeBase == nil ? base.resolveMove(
            dx: Double((move ?? .zero).width), dy: Double((move ?? .zero).height),
            magnet: magnet, mode: mode, divider: divider, inspectorOnRight: inspectorOnRight) : nil
        let moving = moveResolution?.preview ?? base
        let live = resizeBase == base ? moving.resized(dx: Double((resize ?? .zero).width), dy: Double((resize ?? .zero).height)) : moving
        let maximized = mode == .maximized
        let minimized = mode == .minimized
        let width = maximized ? base.containerWidth - 12 : live.width
        let height = maximized ? base.containerHeight - 12 : (minimized ? 44 : live.height)
        let dockingCandidate = moveResolution?.docks == true
        let x = maximized ? 6.0 : live.x
        let y = maximized ? 6.0 : live.y
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                moveHandle
                windowButton(minimized ? "plus" : "minus", label: minimized ? "Restore tools" : "Minimize tools") {
                    mode = mode.toggledMinimize
                }
                windowButton(maximized ? "rectangle.on.rectangle" : "rectangle", label: maximized ? "Restore window size" : "Maximize tools") {
                    mode = mode.toggledMaximize
                }
                windowButton(magnet ? "pin.fill" : "pin.slash",
                             label: magnet ? "Disable magnetic docking" : "Enable magnetic docking",
                             tint: magnet ? palette.mint : Color.secondary) { magnet.toggle() }
                windowButton("xmark", label: "Close floating tools", action: close)
            }.font(.subheadline.weight(.semibold))
            if !minimized {
                Rectangle().fill(palette.hairline).frame(height: 1)
                ScrollView {
                    content.padding(6)
                }.scrollIndicators(.visible)
                if !maximized {
                    HStack { Spacer(); resizeHandle }.frame(height: 44)
                }
            }
        }
        .buttonStyle(.plain)
        .frame(width: CGFloat(width), height: CGFloat(height))
        .background(palette.ground, in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder(dockingCandidate ? palette.mint : palette.hairline,
                                                              lineWidth: dockingCandidate ? 2 : 1)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.35), radius: 8, x: 0, y: 3)
        .position(x: CGFloat(x + width / 2), y: CGFloat(y + height / 2))
        .onDisappear { moveBase = nil; resizeBase = nil }
        // GestureState also resets on cancellation, when onEnded is not called.
        .onChange(of: move == nil) { _, ended in if ended { moveBase = nil } }
        .onChange(of: resize == nil) { _, ended in if ended { resizeBase = nil } }
    }

    private func windowButton(_ symbol: String, label: String, tint: Color = .primary,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 44, height: 44)
        }.buttonStyle(.plain).accessibilityLabel(label)
    }

    private var moveHandle: some View {
        ViewThatFits(in: .horizontal) {
            Label("Tools", systemImage: "line.3.horizontal").fixedSize()
            Image(systemName: "line.3.horizontal")
        }
            .foregroundStyle(palette.mint)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.leading, 10)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($move) { value, state, _ in state = value.translation }
                .onChanged { _ in if mode != .maximized && moveBase == nil { moveBase = base } }
                .onEnded { value in
                    defer { moveBase = nil }
                    guard moveBase == base, resizeBase == nil, mode != .maximized,
                          abs(value.translation.width) + abs(value.translation.height) >= 1 else { return }
                    let resolution = base.resolveMove(dx: Double(value.translation.width),
                        dy: Double(value.translation.height), magnet: magnet, mode: mode,
                        divider: divider, inspectorOnRight: inspectorOnRight)
                    if resolution.docks { dock() }
                    else { commit(resolution.resting) }
                })
            .accessibilityLabel("Move floating tools")
            .accessibilityIdentifier("workspace.floating.title")
            .accessibilityAction(named: Text("Dock tools")) { dock() }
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
            .accessibilityLabel("Resize floating tools")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: commit(base.resized(dx: 30, dy: 24))
                case .decrement: commit(base.resized(dx: -30, dy: -24))
                @unknown default: break
                }
            }
    }
}
