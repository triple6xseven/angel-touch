import SwiftUI

/// Optical chrome for iOS 18 and later. One system backdrop material provides
/// the blurred scene; the shape, tints, directional rim and highlight are ours.
/// No full-screen capture, extra blur pass, timer, or media compositor mutation.
struct EditorGlass: ViewModifier {
    @Environment(\.editorPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = 18

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || contrast == .increased {
            content.background(palette.panel, in: shape)
                .overlay { shape.strokeBorder(palette.hairline).allowsHitTesting(false) }
        } else {
            content.background {
                EditorGlassSurface(radius: radius)
            }
        }
    }
}

private struct EditorGlassSurface: View {
    @Environment(\.editorPalette) private var palette
    let radius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let tint = LinearGradient(colors: [palette.raised.opacity(0.82), palette.panel.opacity(0.42)],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        let sheen = LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.03), .clear],
                                   startPoint: .top, endPoint: .bottom)
        let rim = LinearGradient(colors: [Color.white.opacity(0.44), palette.lavender.opacity(0.23),
                                          Color.black.opacity(0.34), palette.mint.opacity(0.36)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing)
        shape.fill(.regularMaterial)
            .overlay { shape.fill(tint) }
            .overlay { shape.fill(sheen) }
            .overlay { shape.strokeBorder(rim, lineWidth: 1) }
            .shadow(color: .black.opacity(0.17), radius: 5, x: 0, y: 3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// A real operation status; use indeterminate ProgressView when the work has
/// no observable total. No fabricated percent or time estimate.
struct EditorTaskBar: View {
    let title: String
    var completed: Int? = nil
    var total: Int? = nil
    let cancel: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(LocalizedStringKey(title)).font(.caption.weight(.semibold))
                    .lineLimit(2)
                if let completed, let total, total > 0 {
                    HStack(spacing: 8) {
                        ProgressView(value: Double(min(total, max(0, completed))), total: Double(total))
                            .accessibilityValue(Text("\(min(total, max(0, completed))) / \(total)"))
                        Text("\(max(0, total - completed)) left").font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            Spacer(minLength: 4)
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill").font(.title3)
                    .frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Cancel operation")
        }
        .padding(.leading, 14).padding(.trailing, 4)
        .modifier(EditorGlass(radius: 16))
        .accessibilityElement(children: .contain)
    }
}


/// Nonmodal result/error banner. Full text remains accessible on demand, and
/// a notice never intercepts other editor gestures or expires without user action.
struct EditorNoticeBanner: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: String
    let dismiss: () -> Void
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(palette.mint)
                .frame(width: 24, height: 44)
                .accessibilityHidden(true)
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Workspace update").font(.caption.weight(.semibold))
                    Text(NSLocalizedString(message, comment: ""))
                        .font(.subheadline)
                        .lineLimit(expanded || typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                    if !typeSize.isAccessibilitySize {
                        Text(expanded ? "Show less" : "Show details")
                            .font(.caption2.weight(.medium)).foregroundStyle(palette.mint)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button(action: dismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3).frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Dismiss notification")
        }
        .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 6)
        .modifier(EditorGlass(radius: 14))
        .accessibilityElement(children: .contain)
    }
}
