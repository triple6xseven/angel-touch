import SwiftUI

/// Native glass on SDKs/devices that support it; a single native material on
/// older iPhones. Reduce Transparency gets an opaque, high-contrast surface.
/// Keep the media itself out of this modifier.
struct EditorGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var radius: CGFloat = 18
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency {
            content.background(EditorPalette.panel, in: shape)
                .overlay { shape.strokeBorder(EditorPalette.hairline).allowsHitTesting(false) }
        } else {
#if compiler(>=6.2)
            if #available(iOS 26, *) {
                content.glassEffect(.regular, in: shape)
            } else {
                content.background(.regularMaterial, in: shape)
                    .overlay { shape.strokeBorder(EditorPalette.hairline).allowsHitTesting(false) }
            }
#else
            content.background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(EditorPalette.hairline).allowsHitTesting(false) }
#endif
        }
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
