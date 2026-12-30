import SwiftUI

/// Optical chrome for iOS 18 and later. One system backdrop material provides
/// the blurred scene; the shape, tints, directional rim and highlight are ours.
/// No full-screen capture, extra blur pass, timer, or media compositor mutation.
struct EditorGlass: ViewModifier {
    @Environment(\.editorPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var pressed = false
    var radius: CGFloat = 18

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if reduceTransparency || contrast == .increased {
            content.background(palette.panel, in: shape)
                .overlay { shape.strokeBorder(palette.hairline).allowsHitTesting(false) }
        } else if palette.theme == .experimentalGlass {
            // The optical response changes only decoration. The editor's
            // layout and control hit regions never scale or move.
            content.background {
                ExperimentalGlassSurface(radius: radius, pressed: pressed,
                                         reduceMotion: reduceMotion)
            }
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.01, maximumDistance: 12)
                .updating($pressed) { value, state, _ in state = value })
        } else {
            content.background {
                EditorGlassSurface(radius: radius)
            }
        }
    }
}

/// One native material, a pearlescent directional lens and two fine edge
/// highlights. No capture of the media, no persistent render loop, no
/// deformation of the app content. A press animates the optical surface only.
private struct ExperimentalGlassSurface: View {
    @Environment(\.editorPalette) private var palette
    let radius: CGFloat
    let pressed: Bool
    let reduceMotion: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius + 4, style: .continuous)
        shape.fill(.regularMaterial)
            .overlay {
                shape.fill(LinearGradient(colors: [
                    palette.raised.opacity(pressed ? 0.9 : 0.65),
                    palette.panel.opacity(0.48),
                    palette.ground.opacity(0.7)
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.fill(RadialGradient(colors: [
                    .white.opacity(pressed ? 0.35 : 0.18),
                    palette.lavender.opacity(pressed ? 0.18 : 0.08), .clear
                ], center: .topLeading, startRadius: 0, endRadius: 160))
            }
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [
                    .white.opacity(pressed ? 0.92 : 0.58),
                    palette.lavender.opacity(0.32), .black.opacity(0.35),
                    palette.mint.opacity(pressed ? 0.72 : 0.36)
                ], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.5)
            }
            .overlay {
                shape.inset(by: 3).strokeBorder(LinearGradient(colors: [
                    .white.opacity(pressed ? 0.26 : 0.12), .clear,
                    palette.lavender.opacity(0.12)
                ], startPoint: .top, endPoint: .bottom), lineWidth: 1)
            }
            .shadow(color: palette.lavender.opacity(pressed ? 0.25 : 0.08),
                    radius: pressed ? 11 : 5, x: 0, y: 1)
            .shadow(color: .black.opacity(0.25), radius: 7, x: 0, y: 5)
            .scaleEffect(pressed && !reduceMotion ? 1.015 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.27, dampingFraction: 0.74), value: pressed)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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
