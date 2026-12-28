import SwiftUI
import EditingCore

/// A resizable pair of child panels, backed by an immutable editing session.
/// Live drag changes only local layout; save the fraction once on release.
struct LandscapeDock<Preview: View, Inspector: View>: View {
    @Environment(\.editorPalette) private var palette
    @Binding var fraction: Double
    let previewOnRight: Bool
    let preview: (CGSize) -> Preview
    let inspector: Inspector
    @GestureState private var translation: CGFloat = 0
    @State private var dragWidth: Double?
    @State private var dragStartFraction: Double?

    init(fraction: Binding<Double>, previewOnRight: Bool,
         @ViewBuilder preview: @escaping (CGSize) -> Preview,
         @ViewBuilder inspector: () -> Inspector) {
        _fraction = fraction
        self.previewOnRight = previewOnRight
        self.preview = preview
        self.inspector = inspector()
    }

    var body: some View {
        GeometryReader { proxy in
            if let base = LandscapeWorkspaceLayout(containerWidth: Double(proxy.size.width),
                                                   previewFraction: fraction) {
                let direction = previewOnRight ? -1.0 : 1.0
                let validDrag = dragWidth == nil || dragWidth == base.usableWidth
                let current = base.resized(translation: validDrag ? Double(translation) * direction : 0)
                arrangement(current, base: base, height: proxy.size.height, width: proxy.size.width)
            } else {
                ScrollView {
                    preview(proxy.size)
                    inspector
                }
            }
        }
    }

    private func arrangement(_ layout: LandscapeWorkspaceLayout, base: LandscapeWorkspaceLayout,
                             height: CGFloat, width: CGFloat) -> some View {
        let previewWidth = CGFloat(layout.previewWidth)
        let inspectorWidth = CGFloat(layout.inspectorWidth)
        let dividerWidth = CGFloat(LandscapeWorkspaceLayout.dividerWidth)
        let previewX = previewOnRight ? width - previewWidth / 2 : previewWidth / 2
        let inspectorX = previewOnRight ? inspectorWidth / 2 : width - inspectorWidth / 2
        let dividerX = previewOnRight ? inspectorWidth + dividerWidth / 2 : previewWidth + dividerWidth / 2
        return ZStack {
            preview(CGSize(width: previewWidth, height: height))
                .frame(width: previewWidth, height: height, alignment: .top)
                .position(x: previewX, y: height / 2)
            inspector
                .frame(width: inspectorWidth, height: height, alignment: .top)
                .position(x: inspectorX, y: height / 2)
            divider(base: base)
                .frame(width: dividerWidth, height: height)
                .position(x: dividerX, y: height / 2)
        }
    }

    private func commitResize(base: LandscapeWorkspaceLayout, translation: Double) {
        let next = base.resized(translation: translation)
        // Do not overwrite the user's wide-screen ratio when a narrow layout
        // is only temporarily clamped, or upon a vertical/no-op drag.
        guard abs(next.previewWidth - base.previewWidth) >= 0.5 else { return }
        fraction = next.previewFraction
    }

    private func divider(base: LandscapeWorkspaceLayout) -> some View {
        let sign = previewOnRight ? -1.0 : 1.0
        return ZStack {
            Rectangle().fill(Color.clear)
            Capsule().fill(palette.hairline).frame(width: 3, height: 48)
            Image(systemName: "arrow.left.and.right")
                .font(.caption.weight(.bold)).foregroundStyle(palette.mint)
                .frame(width: 30, height: 34)
                .background(palette.panel, in: RoundedRectangle(cornerRadius: 9))
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .updating($translation) { value, state, _ in state = value.translation.width }
            .onChanged { _ in
                if dragWidth == nil { dragWidth = base.usableWidth; dragStartFraction = fraction }
            }
            .onEnded { value in
                defer { dragWidth = nil; dragStartFraction = nil }
                let delta = Double(value.translation.width) * sign
                guard dragWidth == base.usableWidth, dragStartFraction == fraction, abs(delta) >= 1 else { return }
                commitResize(base: base, translation: delta)
            })
        .onDisappear { dragWidth = nil; dragStartFraction = nil }
        .accessibilityLabel("Resize preview and editor panels")
        .accessibilityValue("\(Int(base.previewFraction * 100))%")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: commitResize(base: base, translation: 24)
            case .decrement: commitResize(base: base, translation: -24)
            @unknown default: break
            }
        }
    }
}
